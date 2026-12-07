"""`sert mutate [paths...]`: zero-copy Ouro AST mutation testing over headless specs."""

from __future__ import annotations

import argparse
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from contextlib import suppress
from dataclasses import dataclass
import hashlib
import io
import json
import os
from pathlib import Path
import posixpath
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from typing import Any

from sert import VERSION, agent, config as config_mod, coverage as coverage_mod, fetch, graph, ouro_ast, run as run_mod
from sert.util import FAILED, SertError, add_format_args, annotate, as_list, interrupt, on_github_actions, step_summary, strip_jsonc, write_atomic

ALL_OPERATORS = ("stmt_del", "ret_val", "cond_inv", "rel_flip", "arith_op", "logic_op", "math_fn", "off_by_one", "nil_guard", "remote_guard")
SWITCH = STAGED_SWITCH = "_SERT_M.id"
MUTANT_PREAMBLE = 'local _SERT_OK, _SERT_RAW = pcall(require, "@__SERT_MUTANT"); local _SERT_M: any = if _SERT_OK and type(_SERT_RAW) == "table" then _SERT_RAW else { id = 0, h = function() return false end }; '
DETECTED, BATCH_TIMEOUT_FACTOR, DEFAULT_TIMEOUT, MIN_MUTANT_TIMEOUT, BATCH_SIZE, PROCESS_BOOT_MS, MAX_CACHE_ENTRIES = ("KILLED",), 16.0, 5.0, 2.0, 32, 120.0, 16384
MAX_INDIVIDUAL_ROUTE_STAGES, MAX_TRACE_INDIVIDUAL_STAGES, TARGET_BATCH_MS, EXPECTED_SURVIVAL_WEIGHT, LATE_STAGE_SURVIVAL_WEIGHT = 2, 6, 12000.0, 0.30, 0.90
COV_OVERHEAD_FACTOR, BASELINE_TIMEOUT_FACTOR, BASELINE_TIMEOUT_FLOOR, BASELINE_FACTOR = 0.65, 4.0, 30.0, 3.5
WORK_DIR = Path(".sert") / "mutate"
TRACE_MAP_FILE, CACHE_FILE = WORK_DIR / "trace-map.json", WORK_DIR / "cache.json"

_FLIP_MAP = {"<=": "<", ">=": ">", "<": ">", ">": "<", "==": "~=", "~=": "=="}
_ARITH_MAP = {"+": "-", "-": "+", "*": "/", "/": "*", "//": "*", "%": "*"}
_COMPOUND_FLIP_MAP = {"+=": "-=", "-=": "+=", "*=": "/=", "/=": "*=", "//=": "*=", "%=": "*="}
_LOGIC_MAP, _MATH_FN_MAP = {"and": "or", "or": "and"}, {"min": "max", "max": "min", "floor": "ceil", "ceil": "floor"}
_NEWLINE_RE, _TRACE_LINE_RE = re.compile(r"\r\n|\r|\n"), re.compile(r"^\[sert-trace\]\s+(\d+)\|([^|]*)\|([^|]*)\|([^|]*)\|(.*)$")
_BATCH_LINE_RE, _COMPILE_ERR_LINE_RE, _AT_LINE_RE = re.compile(r"^\[sert-mutant\]\s*(\d+)=(KILLED|SURVIVED)\s*$"), re.compile(r":(\d+):|\((\d+),\d+\)|at line (\d+)"), re.compile(r"at line (\d+)")
_SPEC_TOKEN_RE, _SPEC_STEM_STOPWORDS = re.compile(r"[A-Z]?[a-z]+|[A-Z]+(?=[A-Z][a-z]|\d|\b)|[A-Z]+|\d+"), frozenset({"and", "init", "shared", "src", "client", "server"})
_SKIP_ANYWHERE, _SKIP_ROOT_DIRS, _SKIP_IN_SERT = frozenset({".git", ".hg", ".svn", "node_modules", "__pycache__", ".venv", "venv"}), frozenset({"python", "docs", "dist", "build", "actions", ".github"}), frozenset({"mutate", "fuzz", "bin", "cache"})
_LUAU_OVERLAY_SUFFIXES, _DRIVE_RE = (".luau", ".lua", ".json", ".txt", ".toml"), coverage_mod._DRIVE_RE

_BENIGN_CALL_RE = re.compile(
    r"^\s*(?:task\.(?:wait|spawn|defer|delay|cancel)|(?:Util\.)?Defer\.wait|warn|print|debug\.[A-Za-z_]+|"
    r"(?:Util\.)?(?:log|Logger\.[A-Za-z_]+)|table\.(?:sort|clear)|[A-Za-z0-9_.]*Messaging(?:Service)?:(?:Publish|Subscribe)Async|"
    r"[A-Za-z0-9_.\[\]]+:(?:Disconnect|DisconnectAll|Destroy|ClearAllChildren|MakeJoints|BreakJoints|MoveTo|PivotTo|SetPrimaryPartCFrame|Play|Stop|Pause|Resume|CaptureFocus|ReleaseFocus|SetCore|SetCoreGuiEnabled|ApplyDescription|ApplyDescriptionReset))\s*(?:\(|\{|\"|'|\[|`)"
)
_BENIGN_TAIL_RE = re.compile(r"(?:^select\s*\(\s*2\s*,|:(?:Connect|Once|Wait|Fire|Destroy)\s*\(|\bcleanup\s*\()")
_COSMETIC_PROP_RE = re.compile(
    r"\.(?:AnchorPoint|AutomaticSize|AutomaticCanvasSize|BackgroundColor3|BackgroundTransparency|BorderColor3|BorderSizePixel|CanvasSize|ClipsDescendants|ElasticBehavior|FillDirection|Font|FontFace|"
    r"HorizontalAlignment|Image|ImageColor3|ImageRectOffset|ImageRectSize|ImageTransparency|LayoutOrder|Padding|Position|RichText|Rotation|ScaleType|ScrollBarImageColor3|ScrollBarImageTransparency|ScrollBarThickness|"
    r"ScrollingDirection|Size|SliceCenter|SortOrder|TextColor3|TextScaled|TextSize|TextStrokeColor3|TextStrokeTransparency|TextTransparency|TextTruncate|TextWrapped|TextXAlignment|TextYAlignment|"
    r"VerticalAlignment|ZIndex|BrickColor|Color|Material|Reflectance|CastShadow|Massless|AssemblyLinearVelocity|AssemblyAngularVelocity|Velocity|RotVelocity|CFrame|Orientation|"
    r"SoundId|Volume|PlaybackSpeed|Looped|TimePosition|EmitterSize|RollOffMaxDistance|RollOffMinDistance|Texture|TextureId|TextureID|MeshId|MeshType|Scale|Offset|Brightness|Range|Shadows|"
    r"LightEmission|LightInfluence|Lifetime|Rate|Speed|SpreadAngle|Drag|Acceleration|LockedToPart|CornerRadius)\b"
)
_EXPR_OP_ORDER = ("rel_flip", "cond_inv", "arith_op", "logic_op", "math_fn", "off_by_one", "nil_guard", "remote_guard")
_TOKEN_MAPS = {"rel_flip": (_FLIP_MAP, "tok"), "arith_op": (_ARITH_MAP, "tok"), "logic_op": (_LOGIC_MAP, "tok"), "math_fn": (_MATH_FN_MAP, "name")}


@dataclass
class Mutant:
    id: int; file: str; line: int; op: str; original: str; mutated: str
    spec_filter: str | None = None; status: str = "PENDING"; covering_specs: tuple[str, ...] = ()
    line_key: int = 0; top_level: bool = False; test_indices: tuple[int, ...] = (); end_line: int = 0
    def line_span(self) -> tuple[int, int]: return self.line, max(self.line, self.end_line)


def _wrap_trace(trace_key: int, stmt: str) -> str:
    return f"if {SWITCH} == -1 then _SERT_M.h({trace_key}) end {stmt}"


def _guard_token_fusion(left: bytes, right: bytes, repl: str) -> str:
    if not repl: return repl
    if repl.startswith("-") and right.startswith(b"-"): repl += " "
    if repl[0].isalpha() and left and (chr(left[-1]).isalnum() or left[-1] == ord("_")): repl = " " + repl
    if repl[-1].isalpha() and right and (chr(right[0]).isalnum() or right[0] == ord("_")): repl += " "
    return repl


def _strip_comments_and_flatten(raw: bytes, start: int, finish: int, comments: list[list[int]], splice: tuple[int, int, str] | None = None) -> str:
    sub_edits: list[tuple[int, int, bytes]] = []
    es = ee = -1
    if splice is not None:
        es, ee, repl = splice
        sub_edits.append((es - start, ee - start, _guard_token_fusion(raw[start:es], raw[ee:finish], repl).encode("utf-8")))
    for cs_raw, ce_raw in comments:
        cs, ce = max(int(cs_raw), start), min(int(ce_raw), finish)
        if cs < ce and (splice is None or ce <= es or cs >= ee): sub_edits.append((cs - start, ce - start, b" "))
    buf = bytearray(raw[start:finish])
    for rel_s, rel_e, data in sorted(sub_edits, key=lambda it: (it[0], it[1]), reverse=True): buf[rel_s:rel_e] = data
    return _NEWLINE_RE.sub(" ", buf.decode("utf-8"))


def _build_expr_mutants(raw: bytes, expr_start: int, expr_finish: int, expr_sites: list[dict[str, Any]], comments: list[list[int]], ops: set[str], *, has_logic: bool = False, skip_simple_eq: bool = False, allow_nil_guard: bool = False, in_remote: bool = False, has_closures: bool = False, has_multiline_str: bool = False) -> list[tuple[str, str]]:
    if not expr_sites or has_closures or has_multiline_str: return []
    buckets: dict[str, list[tuple[str, str]]] = {k: [] for k in _EXPR_OP_ORDER}
    for site in expr_sites:
        if (op_kind := site["op"]) not in ops: continue
        s, e, repl = int(site["start"]), int(site["finish"]), None
        if op_kind in _TOKEN_MAPS:
            tmap, field = _TOKEN_MAPS[op_kind]
            tok = str(site[field])
            if op_kind == "rel_flip" and skip_simple_eq and not has_logic and tok in ("==", "~="): continue
            repl = tmap.get(tok)
        elif op_kind == "cond_inv": repl = f"not ({_strip_comments_and_flatten(raw, s, e, comments).strip()})"
        elif op_kind == "off_by_one": repl = f"({_strip_comments_and_flatten(raw, s, e, comments)} - 1)"
        elif op_kind == "nil_guard" and allow_nil_guard: repl = ""
        elif op_kind == "remote_guard" and in_remote: repl = str(site["rep"])
        if repl is not None: buckets[op_kind].append((op_kind, _strip_comments_and_flatten(raw, expr_start, expr_finish, comments, (s, e, repl))))
    return [item for k in _EXPR_OP_ORDER for item in buckets[k]]


def _apply_byte_edits(raw: bytes, edits: list[tuple[int, int, int, bytes]]) -> str:
    if not edits: return raw.decode("utf-8")
    buf = bytearray(raw)
    for start, end, _prio, data in sorted(edits, key=lambda it: (it[0], it[1], -it[2]), reverse=True): buf[start:end] = data
    return buf.decode("utf-8")


def instrument_source(source_text: str, covered_lines: dict[int, bool] | set[int], *, file_path: str = "<input>", start_id: int = 1, operators: tuple[str, ...] | set[str] = ALL_OPERATORS, max_mutants: int | None = None, spec_filter: str | None = None, benign_calls: list[str] | tuple[str, ...] = (), cosmetic_props: list[str] | tuple[str, ...] = (), ast_data: dict[str, Any] | None = None, luau_bin: str | None = None, runner: str = "luau") -> tuple[str, list[Mutant]]:
    if file_path.replace("\\", "/").endswith("core/mutant.luau") or not source_text.strip(): return source_text, []
    ast_data = ouro_ast.extract_one("mutate", source_text, file_path=file_path, luau_bin=luau_bin, runner=runner) if ast_data is None else ast_data
    if not ast_data.get("ok"):
        print(f"mutate: skipping {ouro_ast.format_diagnostics(file_path, ast_data)}", file=sys.stderr); return source_text, []
    if not (sites := list(ast_data.get("sites") or ())): return source_text, []

    cov_map = {ln: True for ln in covered_lines} if isinstance(covered_lines, set) else dict(covered_lines)
    ops, raw, has_functions = set(operators), source_text.encode("utf-8"), bool(ast_data.get("hasFunctions"))
    extra_benign_res = [re.compile(p) for p in benign_calls if p]
    extra_cosmetic_re = re.compile(r"\.(?:" + "|".join(re.escape(p) for p in cosmetic_props if p) + r")\b") if cosmetic_props else None
    edits, mutants, next_id, cur_line, cur_end, cur_top = [], [], start_id, 0, 0, False

    room = lambda pending=0: max_mutants is None or len(mutants) + pending < max_mutants
    add_edit = lambda s, e, p, t: edits.append((s, e, p, t.encode("utf-8")))

    def add_mutant(op: str, orig: str, mutated: str, *, trace_key: int | None = None) -> int:
        nonlocal next_id
        mid = next_id; next_id += 1
        mutants.append(Mutant(mid, file_path, cur_line, op, orig, mutated, spec_filter, line_key=(mid if trace_key is None else trace_key), top_level=cur_top, end_line=cur_end))
        return mid

    def emit_switch(items: list[tuple[str, str, str]], orig_desc: str, *, trace_key: int | None = None) -> tuple[int, list[str]]:
        tk, clauses = trace_key, []
        for idx, (op_n, body, desc) in enumerate(items):
            mid = add_mutant(op_n, orig_desc, desc, trace_key=tk)
            if tk is None: tk = mid
            clauses.append(f"{'if' if idx == 0 else 'elseif'} {SWITCH} == {mid} then {body}")
        assert tk is not None
        return tk, clauses

    def emit_stmt_del(ss: int, se: int, stmt_flat: str) -> None:
        mid_del = add_mutant("stmt_del", stmt_flat, "-- deleted statement")
        add_edit(ss, ss, 30, f"if {SWITCH} == -1 then _SERT_M.h({mid_del}) end if {SWITCH} ~= {mid_del} then ")
        add_edit(se, se, 1, " end")

    val_muts = lambda v, in_rem, allow_nil=True: _build_expr_mutants(raw, int(v["start"]), int(v["finish"]), v.get("exprSites") or [], v.get("comments") or [], ops, has_logic=bool(v.get("hasLogic")), allow_nil_guard=allow_nil, in_remote=in_rem, has_closures=bool(v.get("isFunctionExpr") or v.get("hasClosures")), has_multiline_str=bool(v.get("hasMultilineString")))

    for site in sites:
        if max_mutants is not None and len(mutants) >= max_mutants: break
        line_no, end_line, is_top = int(site["line"]), int(site.get("endLine", site["line"])), bool(site.get("topLevel"))
        if not any(cov_map.get(ln, False) for ln in range(line_no, end_line + 1)) or (has_functions and is_top): continue
        cur_line, cur_end, cur_top, kind, in_rem = line_no, end_line, is_top, str(site["kind"]), bool(site.get("inRemote"))

        if kind == "cond":
            if site.get("hasClosures") or site.get("hasMultilineString"): continue
            kw, cs, ce, comments = str(site["kw"]), int(site["condStart"]), int(site["condFinish"]), site.get("comments") or []
            cond_orig, cond_flat = raw[cs:ce].decode("utf-8"), _strip_comments_and_flatten(raw, cs, ce, comments)
            closer = " do" if kw == "while" else (" then" if kw in ("if", "elseif") else "")
            has_inv = "cond_inv" in ops and not (kw in ("while", "until") and bool(site.get("trivialConst"))) and room()
            c_items = [("cond_inv", f"not ({cond_flat})", f"{kw} not ({cond_flat}){closer}")] if has_inv else []
            for op_n, me in _build_expr_mutants(raw, cs, ce, site.get("exprSites") or [], comments, ops, has_logic=bool(site.get("hasLogic")), skip_simple_eq=has_inv, in_remote=in_rem):
                if not room(len(c_items)): break
                c_items.append((op_n, f"({me})", f"{kw} {me}{closer}"))
            if c_items:
                tk, clauses = emit_switch(c_items, f"{kw} {cond_flat}{closer}")
                add_edit(cs, ce, 10, f"({' '.join(clauses)} elseif {SWITCH} == -1 and _SERT_M.h({tk}) then false else ({cond_orig}))")

        elif kind == "return":
            values: list[dict[str, Any]] = site.get("values") or []
            if not values or any(v.get("isFunctionExpr") or v.get("hasClosures") or v.get("hasMultilineString") for v in values) or (len(values) == 1 and values[0].get("isNilLiteral")): continue
            ss, se, comments = int(site["start"]), int(site["finish"]), site.get("comments") or []
            stmt_flat, rhs_start = _strip_comments_and_flatten(raw, ss, se, comments), int(values[0]["start"])
            rhs_orig, rhs_flat = raw[rhs_start:se].decode("utf-8"), _strip_comments_and_flatten(raw, rhs_start, se, comments)
            seg_flats = [_strip_comments_and_flatten(raw, int(v["start"]), int(v["finish"]), v.get("comments") or []) for v in values]
            if values[0].get("isBoolLiteral"):
                val_s, inv_s = ("true", "false") if values[0].get("boolValue") else ("false", "true")
                if len(values) == 1:
                    if "ret_val" in ops and room():
                        mid = add_mutant("ret_val", stmt_flat, f"return {inv_s}")
                        add_edit(ss, se, 10, _wrap_trace(mid, f"return if {SWITCH} == {mid} then {inv_s} else {val_s}"))
                    continue
                r_items = [("ret_val", f"return {inv_s}", f"return {inv_s}")] if ("ret_val" in ops and room()) else []
                for j in range(1, len(values)):
                    for op_n, me in val_muts(values[j], in_rem):
                        if not room(len(r_items)): break
                        rs = f"return {', '.join(me if k == j else seg_flats[k] for k in range(len(values)))}"
                        r_items.append((op_n, rs, rs))
            else:
                r_items, has_bool_flip = [], False
                for j, v in enumerate(values):
                    for op_n, me in val_muts(v, in_rem):
                        if not room(len(r_items)): break
                        if op_n in ("rel_flip", "logic_op") and len(values) == 1: has_bool_flip = True
                        rs = f"return {', '.join(me if k == j else seg_flats[k] for k in range(len(values)))}"
                        r_items.append((op_n, rs, rs))
                benign_tail = bool(values[0].get("isStringLiteral")) or bool(_BENIGN_CALL_RE.match(rhs_flat)) or bool(_BENIGN_TAIL_RE.search(rhs_flat))
                if "ret_val" in ops and not site.get("isEarlyGuard") and not benign_tail and not has_bool_flip and not values[0].get("isNilLiteral") and room(len(r_items)):
                    r_items.append(("ret_val", "return nil", "return nil"))
            if r_items:
                tk, clauses = emit_switch(r_items, stmt_flat)
                add_edit(ss, se, 10, _wrap_trace(tk, f"{' '.join(clauses)} end return {rhs_orig}"))

        elif kind == "local":
            if not (values := site.get("values") or []): continue
            ss, se, eq_s, num_lhs, comments = int(site["start"]), int(site["finish"]), int(site["eqStart"]), int(site["numVars"]), site.get("comments") or []
            stmt_flat, lhs_decl = _strip_comments_and_flatten(raw, ss, se, comments), _strip_comments_and_flatten(raw, ss, eq_s, comments).rstrip()
            seg_flats, single_mode = [_strip_comments_and_flatten(raw, int(v["start"]), int(v["finish"]), v.get("comments") or []) for v in values], (num_lhs == 1 and len(values) == 1)
            pending_n, first_id, seg_edits = 0, None, []
            for j, v in enumerate(values):
                if not single_mode and j == len(values) - 1 and num_lhs > len(values): continue
                vs, ve, picked = int(v["start"]), int(v["finish"]), []
                for op_n, mr in val_muts(v, in_rem):
                    if not room(pending_n + len(picked)): break
                    picked.append((op_n, f"({mr})", f"{lhs_decl} = {mr if single_mode else ', '.join(mr if k == j else seg_flats[k] for k in range(len(values)))}"))
                if picked:
                    pending_n += len(picked)
                    first_id, clauses = emit_switch(picked, stmt_flat, trace_key=first_id)
                    body = f"{' '.join(clauses)} else ({raw[vs:ve].decode('utf-8')})"
                    seg_edits.append((vs, ve, body if single_mode else f"({body})"))
            if first_id is not None:
                add_edit(ss, ss, 20, f"if {SWITCH} == -1 then _SERT_M.h({first_id}) end ")
                for vs, ve, repl in seg_edits: add_edit(vs, ve, 10, repl)

        elif kind == "for_num":
            if "off_by_one" not in ops or site.get("hasClosures") or site.get("hasMultilineString"): continue
            ss, ts, te, comments = int(site["start"]), int(site["toStart"]), int(site["toFinish"]), site.get("comments") or []
            lim_flat, hdr, picked = _strip_comments_and_flatten(raw, ts, te, comments), _strip_comments_and_flatten(raw, ss, ts, []), []
            for op_n, ml in _build_expr_mutants(raw, ts, te, site.get("exprSites") or [], comments, {"off_by_one"}):
                if not room(len(picked)): break
                picked.append((op_n, ml, f"{hdr}{ml[1:-1] if (ml.startswith('(') and ml.endswith(')') and lim_flat.startswith('#')) else ml} do"))
            if picked:
                tk, clauses = emit_switch(picked, f"{hdr}{lim_flat} do")
                add_edit(ss, ss, 20, f"if {SWITCH} == -1 then _SERT_M.h({tk}) end ")
                add_edit(ts, te, 10, f"({' '.join(clauses)} else ({raw[ts:te].decode('utf-8')}))")

        elif kind in ("assign", "compound"):
            ss, se, comments = int(site["start"]), int(site["finish"]), site.get("comments") or []
            op_tok, lhs_end = (str(site["opTok"]), int(site["opStart"])) if kind == "compound" else ("=", int(site["eqStart"]))
            if not (values := [site["value"]] if kind == "compound" else (site.get("values") or [])): continue
            lhs_flat, stmt_flat = _strip_comments_and_flatten(raw, ss, lhs_end, comments).rstrip(), _strip_comments_and_flatten(raw, ss, se, comments)
            is_cosmetic = bool(_COSMETIC_PROP_RE.search(lhs_flat)) or bool(extra_cosmetic_re and extra_cosmetic_re.search(lhs_flat))
            any_bad = bool(site.get("lhsHasClosures") or site.get("lhsHasMultilineString")) or any(v.get("isFunctionExpr") or v.get("hasClosures") or v.get("hasMultilineString") for v in values)
            s_items: list[tuple[str, str, str]] = []
            if not any_bad:
                seg_flats = [_strip_comments_and_flatten(raw, int(v["start"]), int(v["finish"]), v.get("comments") or []) for v in values]
                if kind == "compound" and op_tok in _COMPOUND_FLIP_MAP and "arith_op" in ops and room():
                    ms = f"{lhs_flat} {_COMPOUND_FLIP_MAP[op_tok]} {seg_flats[0]}"; s_items.append(("arith_op", ms, ms))
                for j, v in enumerate(values):
                    for op_n, me in val_muts(v, in_rem):
                        if not room(len(s_items)): break
                        ms = f"{lhs_flat} {op_tok} {', '.join(me if k == j else seg_flats[k] for k in range(len(values)))}"; s_items.append((op_n, ms, ms))
            do_del = "stmt_del" in ops and not is_cosmetic and room(len(s_items))
            if not s_items and not do_del: continue
            if not s_items: emit_stmt_del(ss, se, stmt_flat)
            else:
                tk, clauses = emit_switch(s_items, stmt_flat)
                stmt_orig = raw[ss:se].decode("utf-8")
                clauses.append(f"elseif {SWITCH} ~= {add_mutant('stmt_del', stmt_flat, '-- deleted statement', trace_key=tk)} then {stmt_orig} end" if do_del else f"else {stmt_orig} end")
                add_edit(ss, se, 10, _wrap_trace(tk, " ".join(clauses)))

        elif kind == "call":
            if "stmt_del" not in ops or not room(): continue
            ss, se = int(site["start"]), int(site["finish"])
            stmt_flat = _NEWLINE_RE.sub(" ", raw[ss:se].decode("utf-8"))
            if not (_BENIGN_CALL_RE.match(stmt_flat) or any(r.search(stmt_flat) for r in extra_benign_res)): emit_stmt_del(ss, se, stmt_flat)

    return _apply_byte_edits(raw, edits), mutants


def _guard_inside(work_root: Path, path: Path) -> Path:
    try:
        base, target = os.path.normcase(str(Path(work_root).resolve())), os.path.normcase(str(Path(path).resolve()))
        inside = os.path.commonpath([base, target]) == base and target != base
    except (OSError, ValueError): inside = False
    if not inside: raise SertError(f"mutate: refusing to write {path}: it resolves outside the mutation overlay {work_root}")
    return path


def _splice_at_byte_offset(text: str, offset: int, prefix: str, suffix: str = "") -> str:
    raw = text.encode("utf-8")
    if offset >= len(raw): return f"{text}{'' if not text or text.endswith(chr(10)) else chr(10)}{prefix}{suffix}"
    return (raw[:offset] + prefix.encode("utf-8") + raw[offset:] + suffix.encode("utf-8")).decode("utf-8")


def wrap_staged_source(instrumented_source: str, original_source: str | None = None) -> str:
    ref_src = original_source if original_source is not None else instrumented_source.replace(SWITCH, "0")
    ref_src, body = ("--" + ref_src[2:] if ref_src.startswith("#!") else ref_src), ("--" + instrumented_source[2:] if instrumented_source.startswith("#!") else instrumented_source)
    ref_ast = ouro_ast.analyze_one(ref_src)
    used = sorted(set(ref_ast.get("globals") or ()) & run_mod.ENV_GLOBAL_SET)
    binding = f"local {', '.join(used)} = {', '.join(f'_ENV.{n}' for n in used)}; " if used else ""
    open_str = f"{MUTANT_PREAMBLE}{run_mod.LEXICAL_MARKER} {binding}"
    offset = int((ref_ast if body == ref_src else ouro_ast.analyze_one(body)).get("firstCodeOffset", 0))
    if offset >= len(body.encode("utf-8")): return f"{body}{'' if not body or body.endswith(chr(10)) else chr(10)}{open_str}return nil end\n"
    return _splice_at_byte_offset(body, offset, open_str, "\nend\n")


def _direct_source(src: str) -> str:
    if SWITCH not in src or MUTANT_PREAMBLE in src: return src
    body = ("--" + src[2:]) if src.startswith("#!") else src
    offset = int(ouro_ast.analyze_one(body).get("firstCodeOffset", 0))
    return src if offset >= len(body.encode("utf-8")) else _splice_at_byte_offset(body, offset, MUTANT_PREAMBLE)


_ACTIVE_PROCS, _ACTIVE_PROCS_LOCK = set(), threading.Lock()


def _kill_active_procs() -> None:
    with _ACTIVE_PROCS_LOCK: procs = list(_ACTIVE_PROCS)
    for proc in procs: run_mod._kill(proc)


def _run_process(cmd: list[str], *, cwd: Path | None = None, timeout: float, capture_output: bool = False, step_timeout: float | None = None) -> subprocess.CompletedProcess[str]:
    proc = subprocess.Popen(cmd, cwd=cwd, stdout=subprocess.PIPE if capture_output else subprocess.DEVNULL, stderr=subprocess.PIPE if capture_output else subprocess.DEVNULL, text=True, encoding="utf-8", errors="replace", start_new_session=(os.name == "posix"))
    with _ACTIVE_PROCS_LOCK: _ACTIVE_PROCS.add(proc)
    try:
        if capture_output and step_timeout is not None and proc.stdout is not None and proc.stderr is not None:
            out_lines, err_chunks, now, sp_out, sp_err = [], [], time.monotonic(), proc.stdout, proc.stderr
            deadline, last_step = now + timeout, [now]
            def _rd_out() -> None:
                for line in iter(sp_out.readline, ""):
                    out_lines.append(line)
                    if _BATCH_LINE_RE.match(line.strip()): last_step[0] = time.monotonic()
            t_out, t_err = threading.Thread(target=_rd_out, daemon=True), threading.Thread(target=lambda: err_chunks.append(sp_err.read()), daemon=True)
            t_out.start(); t_err.start()
            try:
                while True:
                    wait_s = min(deadline, last_step[0] + step_timeout) - time.monotonic()
                    if wait_s <= 0 and proc.poll() is None:
                        run_mod._kill(proc); t_out.join(timeout=2); t_err.join(timeout=2); proc.wait()
                        raise subprocess.TimeoutExpired(cmd, step_timeout, output="".join(out_lines), stderr="".join(err_chunks))
                    try: proc.wait(timeout=max(0.0, min(wait_s, 0.1))); break
                    except subprocess.TimeoutExpired: continue
                t_out.join(timeout=2); t_err.join(timeout=2)
                return subprocess.CompletedProcess(cmd, proc.returncode, "".join(out_lines), "".join(err_chunks))
            except subprocess.TimeoutExpired: raise
            except BaseException: run_mod._kill(proc); raise
            finally: sp_out.close(); sp_err.close()
        try: out, err = proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            run_mod._kill(proc); out, err = proc.communicate()
            raise subprocess.TimeoutExpired(cmd, timeout, output=out, stderr=err) from None
        except BaseException: run_mod._kill(proc); raise
        return subprocess.CompletedProcess(cmd, proc.returncode, out, err)
    finally:
        with _ACTIVE_PROCS_LOCK: _ACTIVE_PROCS.discard(proc)


def _check_staged_compile_err(luau_bin: str, staged_path: Path, runner: str = "luau") -> tuple[bool, str]:
    cmd = [str(luau_bin), "run", str(staged_path)] if (runner == "lute" or Path(str(luau_bin)).stem.lower() == "lute") else [str(luau_bin), str(staged_path)]
    try: res = _run_process(cmd, cwd=staged_path.parent if staged_path.parent.is_dir() else None, timeout=5, capture_output=True)
    except subprocess.TimeoutExpired: return False, ""
    return (True, "") if res.returncode == 0 else (False, f"{res.stderr or ''}\n{res.stdout or ''}")


def _write_unlinked(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists() or path.is_symlink(): path.unlink()
    path.write_text(content, encoding="utf-8")


def _extract_compile_err_lines(err: str) -> list[int]:
    return [int(m.group(1)) for m in _AT_LINE_RE.finditer(err)] + [int(ln_s) for m in _COMPILE_ERR_LINE_RE.finditer(err) if (ln_s := m.group(1) or m.group(2) or m.group(3))]


def _compile_check_source(src: str, original_source: str, wrap: bool) -> str:
    if wrap: return wrap_staged_source(src, original_source)
    direct = _direct_source(src)
    offset = int(ouro_ast.analyze_one(direct).get("firstCodeOffset", 0))
    if offset >= len(direct.encode("utf-8")): return f"{direct}{'' if not direct or direct.endswith(chr(10)) else chr(10)}return function(...) end\n"
    return _splice_at_byte_offset(direct, offset, "return function(...) ", "\nend\n")


def _merge_mutant_spans(mutants: list[Mutant]) -> list[tuple[int, int]]:
    merged: list[tuple[int, int]] = []
    for s, e in sorted(m.line_span() for m in mutants):
        if merged and s <= merged[-1][1]: merged[-1] = (merged[-1][0], max(merged[-1][1], e))
        else: merged.append((s, e))
    return merged


def _apply_span_set(orig_lines: list[str], inst_lines: list[str], spans: list[tuple[int, int]]) -> str:
    active = {ln for s, e in spans for ln in range(s, e + 1)}
    return "\n".join(inst_lines[i] if (i + 1) in active else orig_lines[i] for i in range(len(orig_lines)))


def compile_and_stage_file(luau_bin: str, original_source: str, instrumented_source: str, mutants: list[Mutant], staged_path: Path, *, wrap: bool = True, runner: str = "luau") -> list[Mutant]:
    fmt_final = lambda src: wrap_staged_source(src, original_source) if wrap else _direct_source(src)
    _write_unlinked(staged_path, _compile_check_source(instrumented_source, original_source, wrap))
    ok, err = _check_staged_compile_err(luau_bin, staged_path, runner=runner)
    if ok:
        if not wrap: _write_unlinked(staged_path, fmt_final(instrumented_source))
        return mutants
    orig_lines, inst_lines, spans = original_source.split("\n"), instrumented_source.split("\n"), _merge_mutant_spans(mutants)
    active_spans = list(spans)
    for _ in range(min(32, len(active_spans))):
        if ok or not active_spans: break
        target_span = None
        for ln in _extract_compile_err_lines(err):
            if hit := next((sp for sp in active_spans if sp[0] <= ln <= sp[1]), None): target_span = hit; break
            if nearby := [sp for sp in active_spans if sp[0] <= ln and ln - sp[1] <= 2]: target_span = max(nearby, key=lambda sp: sp[1]); break
        if target_span is None: break
        active_spans.remove(target_span)
        _write_unlinked(staged_path, _compile_check_source(_apply_span_set(orig_lines, inst_lines, active_spans), original_source, wrap))
        ok, err = _check_staged_compile_err(luau_bin, staged_path, runner=runner)
    if ok:
        if not wrap: _write_unlinked(staged_path, fmt_final(_apply_span_set(orig_lines, inst_lines, active_spans)))
        return [m for m in mutants if any(s <= m.line <= e for s, e in active_spans)]
    valid_spans: list[tuple[int, int]] = []
    def _bisect(chunk: list[tuple[int, int]]) -> None:
        if not chunk: return
        _write_unlinked(staged_path, _compile_check_source(_apply_span_set(orig_lines, inst_lines, valid_spans + chunk), original_source, wrap))
        if _check_staged_compile_err(luau_bin, staged_path, runner=runner)[0]: valid_spans.extend(chunk); return
        if len(chunk) > 1: mid = len(chunk) // 2; _bisect(chunk[:mid]); _bisect(chunk[mid:])
    _bisect(spans)
    _write_unlinked(staged_path, fmt_final(_apply_span_set(orig_lines, inst_lines, valid_spans)))
    return [m for m in mutants if any(s <= m.line <= e for s, e in valid_spans)]


def resolve_spec_filter(rel_path: str, specs_map: dict[str, str]) -> str | None:
    best_p, best_f, np = "", None, coverage_mod.norm(rel_path)
    for rp, fs in specs_map.items():
        if (np == (p := coverage_mod.norm(str(rp)).rstrip("/")) or np.startswith(p + "/")) and len(p) > len(best_p): best_p, best_f = p, str(fs)
    return best_f


def _format_mutant_items(mutant_ids: list[int], mutant_tests: dict[int, tuple[int, ...]] | None = None) -> str:
    return ",".join(str(mid) for mid in mutant_ids) if not mutant_tests else ",".join(f"{mid}@{'+'.join(str(i) for i in idxs)}" if (idxs := mutant_tests.get(mid)) else str(mid) for mid in mutant_ids)


def _selector_command(runner: str, luau_bin: str, entry: str, flag: str, mutant_ids: list[int], spec_filter: str | None, codegen: bool = False, program_args=(), mutant_tests=None) -> list[str]:
    sel = f"{flag}={_format_mutant_items(mutant_ids, mutant_tests)}"
    return run_mod.entry_command(runner, str(luau_bin), str(entry), [*program_args, f"{sel}:{spec_filter}" if spec_filter else sel], coverage=False, codegen=codegen)


def _mutant_command(runner: str, luau_bin: str, entry: str, mutant_id: int, spec_filter: str | None, codegen: bool = False, program_args=(), mutant_tests=None) -> list[str]:
    return _selector_command(runner, luau_bin, entry, "--mutant", [mutant_id], spec_filter, codegen, program_args, mutant_tests)


def _mutant_batch_command(runner: str, luau_bin: str, entry: str, mutant_ids: list[int], spec_filter: str | None, codegen: bool = False, program_args=(), mutant_tests=None) -> list[str]:
    return _selector_command(runner, luau_bin, entry, "--mutants", mutant_ids, spec_filter, codegen, program_args, mutant_tests)


def _evaluate_one_mutant(mutant: Mutant, root: Path, runner: str, luau_bin: str, entries: list[str], timeout_sec: float, codegen: bool = False, program_args=(), *, retry_on_timeout: bool = True, mutant_tests=None) -> str:
    for entry in entries:
        cmd = _mutant_command(runner, luau_bin, entry, mutant.id, mutant.spec_filter, codegen=codegen, program_args=program_args, mutant_tests=mutant_tests)
        try: res = _run_process(cmd, cwd=root, timeout=timeout_sec)
        except subprocess.TimeoutExpired:
            if not retry_on_timeout: return "TIMEOUT"
            try: res = _run_process(cmd, cwd=root, timeout=max(timeout_sec * 1.5, timeout_sec + 0.25))
            except subprocess.TimeoutExpired: return "TIMEOUT"
        if res.returncode != 0: return "KILLED"
    return "SURVIVED"


def _run_batch_cmd(batch: list[Mutant], root: Path, runner: str, luau_bin: str, entry: str, timeout_sec: float, codegen: bool, program_args, mutant_tests) -> tuple[list[Mutant], bool]:
    cmd = _mutant_batch_command(runner, luau_bin, entry, [m.id for m in batch], batch[0].spec_filter, codegen=codegen, program_args=program_args, mutant_tests=mutant_tests)
    timed_out = False
    try: out_str = _run_process(cmd, cwd=root, timeout=timeout_sec * min(len(batch), BATCH_TIMEOUT_FACTOR), capture_output=True, step_timeout=timeout_sec).stdout or ""
    except subprocess.TimeoutExpired as exc:
        timed_out, out_str = True, (exc.stdout.decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or ""))
    status_by_id = {int(m.group(1)): m.group(2) for line in out_str.splitlines() if (m := _BATCH_LINE_RE.match(line.strip()))}
    rem = []
    for m in batch:
        if m.id in status_by_id: m.status = status_by_id[m.id]
        else: rem.append(m)
    return rem, timed_out


def _evaluate_batch_on_entry(batch: list[Mutant], root: Path, runner: str, luau_bin: str, entry: str, timeout_sec: float, codegen: bool, program_args, mutant_tests=None) -> None:
    if len(batch) == 1:
        batch[0].status = _evaluate_one_mutant(batch[0], root, runner, luau_bin, [entry], timeout_sec, codegen, program_args, mutant_tests=mutant_tests); return
    rem, timed_out = _run_batch_cmd(batch, root, runner, luau_bin, entry, timeout_sec, codegen, program_args, mutant_tests)
    if not rem: return
    rem[0].status = _evaluate_one_mutant(rem[0], root, runner, luau_bin, [entry], timeout_sec, codegen, program_args, retry_on_timeout=not timed_out, mutant_tests=mutant_tests)
    if len(rem) > 1: _evaluate_batch_on_entry(rem[1:], root, runner, luau_bin, entry, timeout_sec, codegen, program_args, mutant_tests=mutant_tests)


def _evaluate_mutant_batch(batch: list[Mutant], root: Path, runner: str, luau_bin: str, entries: list[str], timeout_sec: float, codegen: bool = False, program_args=(), defer_remaining: bool = False, mutant_tests=None) -> tuple[Mutant | None, list[Mutant]]:
    if not batch or not entries: return None, []
    if len(batch) == 1 or any(m.top_level for m in batch):
        for m in batch: m.status = _evaluate_one_mutant(m, root, runner, luau_bin, entries, timeout_sec, codegen, program_args, mutant_tests=mutant_tests)
        return None, []
    alive = list(batch)
    for idx, entry in enumerate(entries):
        if not alive: break
        if len(entries) == 1 and defer_remaining and len(alive) > 1:
            rem, _ = _run_batch_cmd(alive, root, runner, luau_bin, entry, timeout_sec, codegen, program_args, mutant_tests)
            return (rem[0], rem[1:]) if rem else (None, [])
        _evaluate_batch_on_entry(alive, root, runner, luau_bin, entry, timeout_sec, codegen, program_args, mutant_tests=mutant_tests)
        if idx + 1 < len(entries): alive = [m for m in alive if m.status == "SURVIVED"]
    return None, []


def summarize(mutants: list[Mutant], out=None, max_survived: int = 50, root: Path | None = None) -> float:
    out = sys.stderr if out is None else out
    if not mutants: raise SertError("mutate: no mutants generated (did the spec cover the target files?)")
    by_file: dict[str, list[Mutant]] = {}
    for m in mutants: by_file.setdefault(m.file, []).append(m)
    width = max(28, *(len(name) for name in by_file))
    to_s = lambda ms: f"  ({c} timeout)" if (c := sum(1 for m in ms if m.status == "TIMEOUT")) else ""
    print(f"{'file':{width}} {'score%':>6}  killed/total", file=out)
    tot_det = tot_sc = 0
    for name in sorted(by_file):
        fmuts = by_file[name]
        det, sc = sum(1 for m in fmuts if m.status in DETECTED), sum(1 for m in fmuts if m.status != "TIMEOUT")
        tot_det += det; tot_sc += sc
        print(f"{name:{width}} {(100.0 * det / sc if sc else 0.0):5.1f}%  {det}/{sc}{to_s(fmuts)}", file=out)
    score = (100.0 * tot_det / tot_sc) if tot_sc else 0.0
    print("-" * (width + 24) + f"\n{'TOTAL':{width}} {score:5.1f}%  {tot_det}/{tot_sc}{to_s(mutants)}", file=out)
    file_cache: dict[str, list[str]] = {}
    for status, heading in (("TIMEOUT", "Timed-out mutants ({n}, excluded from score):"), ("SURVIVED", "Surviving mutants ({n}):")):
        if not (items := [m for m in mutants if m.status == status]): continue
        print("\n" + heading.format(n=len(items)), file=out)
        for m in items[:max_survived]:
            print(f"  {m.file}:{m.line} [{m.op}] {m.original} -> {m.mutated}", file=out)
            if status == "SURVIVED":
                if m.file not in file_cache:
                    sp = (Path(root) / m.file) if root is not None else Path(m.file)
                    try: file_cache[m.file] = sp.read_text(encoding="utf-8", errors="replace").splitlines() if sp.is_file() else []
                    except OSError: file_cache[m.file] = []
                if (sl := file_cache[m.file]) and 1 <= m.line <= len(sl):
                    if m.line > 1: print(f"    {m.line - 1} | {sl[m.line - 2]}", file=out)
                    print(f"  - {m.line} | {sl[m.line - 1]}\n  + {m.line} | {m.mutated}", file=out)
                    if m.line < len(sl): print(f"    {m.line + 1} | {sl[m.line]}", file=out)
                flt = f' --filter "{m.spec_filter}"' if m.spec_filter else ""
                print(f"    replay: python3 tools/sert.py run{flt}", file=out)
        if len(items) > max_survived: print(f"  ... and {len(items) - max_survived} more", file=out)
    step_summary(summary_markdown(mutants, score))
    return score


def summary_markdown(mutants: list[Mutant], score: float, max_survived: int = 20) -> str:
    killed, timed_out, survived = sum(1 for m in mutants if m.status == "KILLED"), sum(1 for m in mutants if m.status == "TIMEOUT"), [m for m in mutants if m.status == "SURVIVED"]
    cell = lambda t: t.replace("|", "\\|").replace("`", "'").replace("\n", " ")
    lines = ["## sert mutate", "", f"**Mutation score: {score:.1f}%** ({killed} killed, {f'{timed_out} timed out, ' if timed_out else ''}{len(survived)} survived, {len(mutants)} total)", ""]
    if survived:
        lines += [f"### Surviving mutants ({len(survived)})", "", "| location | operator | statement |", "|---|---|---|", *(f"| `{m.file}:{m.line}` | {m.op} | `{cell(m.original.strip())}` |" for m in survived[:max_survived]), *(["", f"... and {len(survived) - max_survived} more"] if len(survived) > max_survived else []), ""]
    return "\n".join(lines)


def add_parser(subparsers) -> None:
    p = subparsers.add_parser("mutate")
    for flags, kw in (
        (("paths",), dict(nargs="*", help="files or directory prefixes to mutate (default: [mutate].include)")),
        (("-j", "--jobs"), dict(type=int, help="parallel worker count")),
        (("--timeout",), dict(type=float, help=f"per-mutant timeout in seconds (default: {DEFAULT_TIMEOUT:g})")),
        (("--min",), dict(type=float, help="fail below this mutation score percentage")),
        (("--max-mutants",), dict(type=int, metavar="N", help="cap on total mutants evaluated")),
        (("--operators",), dict(help=f"comma-separated subset of {','.join(ALL_OPERATORS)}")),
        (("--diff",), dict(nargs="?", const="HEAD", default=None, metavar="REV", help="only mutate lines modified in git diff since REV")),
        (("--coverage-file",), dict(metavar="FILE", help="LCOV file (default: coverage.out)")),
        (("--no-coverage-run",), dict(action="store_true", help="do not run `sert run --coverage` automatically")),
        (("--no-cache",), dict(action="store_true", help="ignore cached mutant verdicts")),
        (("--strict-cache",), dict(action="store_true", help="hash full transitive dependencies in cache keys")),
    ):
        p.add_argument(*flags, **kw)
    add_format_args(p, agent_help="emit concise agent-friendly output")
    p.add_argument("-a", dest="program_args", nargs=argparse.REMAINDER, default=[], help="arguments for the suite, as `sert run -a`")
    p.set_defaults(func=main)


def _link_file(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    try: os.link(src, dst)
    except OSError: dst.write_bytes(src.read_bytes())


def build_overlay(root: Path, mutated_rels: set[str] | None = None, *, work_dir: Path | None = None, include_sert: bool = False) -> Path:
    """Create a zero-copy Luau overlay using hardlinks (shared by `sert mutate` and `sert fuzz`)."""
    root = Path(os.path.abspath(root))
    work, sert_dir, mutated_set = (work_dir if work_dir is not None else (root / WORK_DIR / "overlay")), root / ".sert", set(mutated_rels or ())
    shutil.rmtree(work, ignore_errors=True); work.mkdir(parents=True, exist_ok=True)
    mutates_sert = include_sert or any(r.startswith(".sert/sert/") for r in mutated_set)
    try:
        for directory, dirs, files in os.walk(root):
            here = Path(directory)
            if here == root: dirs[:] = [d for d in dirs if d not in _SKIP_ANYWHERE and d not in _SKIP_ROOT_DIRS and not (d.startswith(".") and d != ".sert")]
            elif here == sert_dir:
                skip_s, kept = set(_SKIP_IN_SERT) | (set() if mutates_sert else {"sert"}), []
                for d in dirs:
                    if d in skip_s or d in _SKIP_ANYWHERE: continue
                    if (dp := here / d).is_symlink() and (target := dp.resolve()).exists():
                        (work / ".sert").mkdir(parents=True, exist_ok=True)
                        with suppress(OSError): os.symlink(str(target), str(work / ".sert" / d)); continue
                    kept.append(d)
                dirs[:] = kept
            else: dirs[:] = [d for d in dirs if d not in _SKIP_ANYWHERE]
            rel_dir = here.relative_to(root)
            for fname in files:
                if (fname != ".luaurc" and not fname.endswith(_LUAU_OVERLAY_SUFFIXES)) or ((rel_dir / fname).as_posix() if rel_dir != Path(".") else fname) in mutated_set: continue
                if (src_file := here / fname).is_symlink() or not src_file.is_file(): continue
                dst_file = work / rel_dir / fname
                if fname == ".luaurc": dst_file.parent.mkdir(parents=True, exist_ok=True); dst_file.write_bytes(src_file.read_bytes())
                else: _link_file(src_file, dst_file)
        for rel_mut in mutated_set: (work / rel_mut).parent.mkdir(parents=True, exist_ok=True)
    except OSError as err:
        shutil.rmtree(work, ignore_errors=True); raise SertError(f"mutate: cannot create zero-copy overlay in {work}: {err}") from err
    retarget_luaurc_aliases(root, work)
    return work


copy_tree = prepare_overlay = build_overlay


def _retarget(value: str, root: Path, work: Path, luaurc_dir: Path | None = None) -> str:
    if not os.path.isabs(value):
        try: target = ((root if luaurc_dir is None else luaurc_dir) / value).resolve()
        except OSError: return value
        if coverage_rel_path(str(target), root) is None: return str(target)
        work_base = work / luaurc_dir.relative_to(root) if luaurc_dir is not None and luaurc_dir.is_relative_to(root) else work
        return value if (work_base / value).exists() else str(target)
    try:
        if os.path.normcase(str(Path(value).resolve())) == os.path.normcase(str(Path(root).resolve())): return str(work)
    except OSError: return value
    return value if (rel := coverage_rel_path(value, root)) is None or not (work / rel).exists() else str(work / rel)


def _resolve_mutant_module_target(root: Path, work: Path) -> str | None:
    if (work / "src/core/mutant.luau").is_file(): return str((work / "src/core/mutant").resolve())
    if (root / "src/core/mutant.luau").is_file():
        if not (dst := work / "src/core/mutant.luau").exists(): _link_file(root / "src/core/mutant.luau", dst)
        return str((work / "src/core/mutant").resolve())
    if (root_rc := root / ".luaurc").is_file():
        with suppress(OSError, ValueError):
            rc = json.loads(strip_jsonc(root_rc.read_text(encoding="utf-8-sig")))
            if isinstance(rc, dict) and isinstance(al := rc.get("aliases"), dict) and isinstance(sv := al.get("sert"), str):
                sd = Path(_retarget(sv, root, work, root))
                if (cand := (sd if sd.is_absolute() else (work / sd).resolve()) / "core/mutant.luau").is_file(): return str(cand.with_suffix("").resolve())
    for cand in (work / ".sert/sert/src/core/mutant.luau", root / ".sert/sert/src/core/mutant.luau"):
        if cand.is_file(): return str(cand.with_suffix("").resolve())
    if (sc := root / ".sert").is_dir():
        return next((str(f.with_suffix("").resolve()) for f in sc.rglob("mutant.luau") if f.parent.name == "core" and f.is_file()), None)
    return None


def retarget_luaurc_aliases(root: Path, work: Path) -> None:
    mutant_target = _resolve_mutant_module_target(root, work)
    if mutant_target is not None and not (work / ".luaurc").exists():
        _write_unlinked(work / ".luaurc", json.dumps({"aliases": {"__SERT_MUTANT": mutant_target}}, indent=2) + "\n")
    for directory, dirs, files in os.walk(work):
        dirs[:] = [n for n in dirs if n not in _SKIP_ANYWHERE]
        if ".luaurc" not in files or (path := Path(directory) / ".luaurc").is_symlink(): continue
        try: data = json.loads(strip_jsonc(path.read_text(encoding="utf-8-sig")))
        except (OSError, ValueError): continue
        if not isinstance(data, dict): continue
        aliases = data.get("aliases") if isinstance(data.get("aliases"), dict) else ({} if mutant_target is not None else None)
        if aliases is None: continue
        orig_dir = root / Path(directory).relative_to(work)
        moved = {k: (_retarget(v, root, work, orig_dir) if isinstance(v, str) else v) for k, v in aliases.items()}
        if mutant_target is not None: moved["__SERT_MUTANT"] = mutant_target
        if moved != data.get("aliases"):
            data["aliases"] = moved; _write_unlinked(path, json.dumps(data, indent=2) + "\n")


def coverage_rel_path(name: str, root: Path) -> str | None:
    rel = posixpath.normpath(coverage_mod.norm(name, root))
    return None if (rel in (".", "..") or rel.startswith(("../", "/")) or _DRIVE_RE.match(rel) or os.path.isabs(rel)) else rel


def root_relative_coverage(cov_files: dict[str, dict[int, bool]], root: Path) -> dict[str, dict[int, bool]]:
    out, skipped = {}, []
    for name, lines in cov_files.items():
        if (rel := coverage_rel_path(name, root)) is None: skipped.append(name); continue
        merged = out.setdefault(rel, {})
        for num, hit in lines.items(): merged[num] = merged.get(num, False) or hit
    if skipped: print(f"mutate: not mutating coverage entries outside the project root: {skipped[0]}{f' and {len(skipped) - 1} more' if len(skipped) > 1 else ''}", file=sys.stderr)
    return out


def baseline_run(runner: str, luau_bin: str, entry: str, spec_filter: str | None, work_root: Path, timeout_sec: float, codegen: bool = False, program_args=(), *, enforce_limit: bool = True) -> float:
    cmd, hint, started = _mutant_command(runner, luau_bin, entry, 0, spec_filter, codegen=codegen, program_args=program_args), f"; raise --timeout (or [mutate].timeout, now {timeout_sec:g}s) above the suite's run time", time.monotonic()
    try: res = _run_process(cmd, cwd=work_root, timeout=max(timeout_sec * BASELINE_TIMEOUT_FACTOR, BASELINE_TIMEOUT_FLOOR), capture_output=True)
    except subprocess.TimeoutExpired as exc: raise SertError(f"mutate: baseline check timed out on {entry} after {exc.timeout:g}s" + hint)
    elapsed = time.monotonic() - started
    if res.returncode != 0:
        detail = "\n".join(p.strip() for p in (res.stderr, res.stdout) if p and p.strip())
        raise SertError(f"mutate: baseline check failed on {entry} (filter={spec_filter!r}): {detail}")
    if enforce_limit and elapsed > timeout_sec: raise SertError(f"mutate: the unmutated baseline run of {entry} (filter={spec_filter!r}) took {elapsed:.2f}s, longer than the {timeout_sec:g}s per-mutant timeout" + hint)
    return elapsed


def _normalized_tokens_digest(source_text: str) -> str:
    return d if isinstance(d := ouro_ast.analyze_one(source_text).get("tokenDigest"), str) and d else hashlib.sha256(source_text.encode("utf-8")).hexdigest()


def _file_sha256_cached(root: Path, rel_path: str, memo: dict[str, str]) -> str:
    if rel_path not in memo:
        t = root / rel_path
        try: memo[rel_path] = hashlib.sha256(t.read_bytes()).hexdigest() if t.is_file() else "missing"
        except OSError: memo[rel_path] = "missing"
    return memo[rel_path]


def _mutant_cache_key(file_tokens_hash: str, mutant: Mutant, covering_spec_hashes: list[tuple[str, str]], version: str = VERSION, cache_mode: str = "scoped", extra: object = None, env_hash: str | None = None) -> str:
    data = {"file_tokens": file_tokens_hash, "op": mutant.op, "line": mutant.line, "mutated": mutant.mutated, "spec_filter": mutant.spec_filter, "specs": covering_spec_hashes, "version": version, "cache_mode": cache_mode, **({"extra": extra} if extra is not None else {}), **({"env": env_hash} if env_hash is not None else {})}
    return hashlib.sha256(json.dumps(data, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()


def _mutate_env_hash(cfg: config_mod.Config, runner: str, codegen: bool, program_args, all_specs, sha_memo: dict[str, str]) -> str:
    root, cands = cfg.root, {"sert.toml", "sert.local.toml", ".luaurc", "test/.sert-regressions.toml"} | {str(i).replace("\\", "/").lstrip("./") for i in as_list(cfg.table("test").get("setup")) if i}
    if (td := root / "test").is_dir():
        for dp, dnames, fnames in os.walk(td):
            dnames[:] = [d for d in dnames if d not in (".sert", ".git", "node_modules")]
            cands.update((Path(dp) / fn).relative_to(root).as_posix() for fn in fnames if fn in (".config.luau", "init.config.luau") or fn.endswith(".snap"))
    for spec in all_specs:
        sp = (root / spec).parent
        while True:
            cands.update((sp / nm).relative_to(root).as_posix() for nm in (".config.luau", "init.config.luau") if (sp / nm).is_file())
            cands.update(sn.relative_to(root).as_posix() for pd in (sp, sp / "__snapshots__") if pd.is_dir() for sn in pd.glob("*.snap") if sn.is_file())
            if sp == root or root not in sp.parents: break
            sp = sp.parent
    env_files = [(r, _file_sha256_cached(root, r, sha_memo)) for r in sorted(cands) if not r.startswith(".sert/") and (root / r).is_file()]
    return hashlib.sha256(json.dumps({"runner": runner, "codegen": bool(codegen), "program_args": list(program_args), "files": env_files}, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()


_is_preseeded_exact = lambda e: isinstance(e, dict) and "sha256" not in e and e.get("exact") is not False and isinstance(e.get("files"), dict)
_is_verified_cov = lambda e: isinstance(e, dict) and e.get("exact") is not False and "sha256" in e
_is_under_prefix = lambda path, prefixes: any(not (p := raw.strip().lstrip("./").rstrip("/")) or p == "." or path == p or path.startswith(p + "/") for raw in prefixes)
_file_trace_sig = lambda td, lines: hashlib.sha256(json.dumps([td, sorted(set(lines))], separators=(",", ":")).encode("utf-8")).hexdigest()


def _test_only_deps(spec_rel: str, dep_graph: graph.DependencyGraph, include: list[str], exclude: list[str], root: Path) -> set[str]:
    seen, queue, out = {spec_rel}, [spec_rel], set()
    while queue:
        for dep in dep_graph.forward.get(queue.pop(), ()):
            if dep not in seen:
                seen.add(dep)
                if not dep.startswith(".sert/") and not _is_under_prefix(dep, include) and not (exclude and _is_under_prefix(dep, exclude)) and (root / dep).is_file():
                    out.add(dep); queue.append(dep)
    return out


def _load_trace_map(trace_path: Path) -> dict[str, object]:
    with suppress(OSError, ValueError):
        raw = json.loads(trace_path.read_text(encoding="utf-8", errors="replace"))
        if isinstance(raw, dict) and raw.get("version") == 1 and isinstance(raw.get("specs"), dict): return raw
    return {"version": 1, "specs": {}}


def _save_trace_map(trace_path: Path, data: dict[str, object]) -> None:
    with suppress(OSError): write_atomic(trace_path, json.dumps(data, sort_keys=True, separators=(",", ":")).encode("utf-8"))


def _parse_cached_timeout(value: str) -> float | None:
    if not value.startswith("TIMEOUT:"): return None
    try: parsed = float(value.split(":", 1)[1])
    except ValueError: return None
    return parsed if (parsed == parsed and parsed >= 0) else None


def _load_mutant_cache(cache_path: Path) -> dict[str, str]:
    with suppress(OSError, ValueError):
        raw = json.loads(cache_path.read_text(encoding="utf-8", errors="replace"))
        if isinstance(raw, dict) and isinstance(entries := raw.get("entries"), dict):
            return {str(k): str(v) for k, v in entries.items() if isinstance(v, str) and (v in ("KILLED", "SURVIVED") or _parse_cached_timeout(v) is not None)}
    return {}


def _save_mutant_cache(cache_path: Path, entries: dict[str, str]) -> None:
    if len(entries) > MAX_CACHE_ENTRIES:
        for k in list(entries)[: len(entries) - MAX_CACHE_ENTRIES]: entries.pop(k, None)
    with suppress(OSError): write_atomic(cache_path, json.dumps({"version": 1, "entries": entries}, separators=(",", ":")).encode("utf-8"))


def _spec_deps_digest(root: Path, spec_rel: str, files_map: object, dep_graph: graph.DependencyGraph, sha_memo: dict[str, str]) -> str:
    deps = set(dep_graph.dependencies(spec_rel, transitive=True)) | ({sn for rs in files_map if (root / (sn := graph._norm_rel(rs, root))).is_file()} if isinstance(files_map, dict) else set())
    deps.discard(spec_rel)
    return hashlib.sha256(json.dumps([(d, _file_sha256_cached(root, d, sha_memo)) for d in sorted(deps)], separators=(",", ":")).encode("utf-8")).hexdigest()


def _norm_spec_token(path_str: str) -> str:
    c = path_str.strip().lstrip("@=").replace("\\", "/").lower().removeprefix("./")
    return c[:-5].removesuffix(".spec") if c.endswith(".luau") else (c[:-4].removesuffix(".spec") if c.endswith(".lua") else c.removesuffix(".spec"))


def _specs_for_file_filter(spec_filter: str | None, all_specs_norm: list[str]) -> list[str]:
    if not isinstance(spec_filter, str) or not spec_filter.startswith("@file=") or not (wanted := [p for p in (_norm_spec_token(x) for x in spec_filter[6:].split(",")) if p]): return []
    return [s for s in all_specs_norm if any((n := _norm_spec_token(s)) == w or n.rsplit("/", 1)[-1] == w or n.endswith("/" + w) for w in wanted)]


def _prioritize_route_specs(rel_file: str, covering_specs: tuple[str, ...], dep_graph: graph.DependencyGraph, root: Path, specs_cov: dict[str, dict] | None = None) -> tuple[str, ...]:
    if len(covering_specs) <= 1: return covering_specs
    rel_norm = graph._norm_rel(rel_file, root)
    pobj = Path(rel_norm)
    stem = (graph._classify_script_name(pobj.name) or pobj.stem).lower()
    stems, direct = ({stem} if stem and stem != "init" else set()) | {pt.lower() for pt in pobj.parts[:-1] if pt.lower() and pt.lower() not in _SPEC_STEM_STOPWORDS}, dep_graph.reverse.get(rel_norm, set())

    def spec_tokens(rel: str) -> set[str]:
        nm = Path(rel).name
        for suf in (".spec.luau", ".spec.lua", ".luau", ".lua"):
            if nm.endswith(suf): nm = nm[: -len(suf)]; break
        return {nm.lower()} | {t.lower() for t in _SPEC_TOKEN_RE.findall(nm) if t.lower() not in _SPEC_STEM_STOPWORDS}

    t1, t2, t3 = [], [], []
    for sp in covering_specs: (t1 if spec_tokens(sp) & stems else (t2 if graph._norm_rel(sp, root) in direct else t3)).append(sp)

    def _rank(tier: list[str]) -> list[str]:
        if not specs_cov or len(tier) <= 1: return tier
        counts = {sp: len(h) if isinstance(e := specs_cov.get(graph._norm_rel(sp, root)), dict) and isinstance(fm := e.get("files"), dict) and isinstance(h := fm.get(rel_norm), list) else 0 for sp in tier}
        return tier if (mx := max(counts.values(), default=0)) <= 0 else [sp for _i, sp in sorted(enumerate(tier), key=lambda pair: (0 if counts[pair[1]] >= mx * 0.5 else 1, pair[0]))]

    return tuple(_rank(t1) + _rank(t2) + _rank(t3))


def _resolve_probe_cov_rel(src_name: str, probe_dir: Path, work_root: Path, root: Path) -> str | None:
    rel = coverage_rel_path(src_name, work_root) or coverage_rel_path(src_name, root)
    if rel is None and not os.path.isabs(src_name):
        cand = str((probe_dir / src_name).resolve())
        rel = coverage_rel_path(cand, work_root) or coverage_rel_path(cand, root)
    return rel.removeprefix(".sert/mutate/overlay/") if rel is not None else None


def _collect_per_spec_trace(root: Path, work_root: Path, luau_bin: str, entries: list[str], specs_to_probe: list[str], pool: ThreadPoolExecutor, timeout_sec: float, codegen: bool, program_args, key_to_file_line: dict[int, tuple[str, int]]) -> dict[str, dict[str, object]]:
    if not specs_to_probe or not entries: return {}
    probe_timeout = max(timeout_sec * BASELINE_TIMEOUT_FACTOR, BASELINE_TIMEOUT_FLOOR)

    def probe_one(idx: int, spec: str) -> tuple[str, dict[str, object] | None]:
        pdir = work_root.parent / f"cov-{idx}"
        shutil.rmtree(pdir, ignore_errors=True); pdir.mkdir(parents=True, exist_ok=True)
        try:
            targets, extra = ([spec] if spec in entries else list(entries)), [*program_args, *([] if spec in entries else [f"--filter=@file={spec}"]), "--trace-mutants", "--silent"]
            merged_hits, traced_tests, got_cov, all_ok, started = {}, [], False, True, time.monotonic()
            for entry in targets:
                cf = pdir / "coverage.out"; cf.unlink(missing_ok=True)
                st = work_root / entry if (work_root / entry).is_file() else root / entry
                try: res = _run_process(run_mod.entry_command("luau", luau_bin, str(st.resolve()), extra, coverage=True, codegen=codegen), cwd=pdir, timeout=probe_timeout, capture_output=True)
                except (subprocess.TimeoutExpired, OSError): all_ok = False; continue
                if res.returncode != 0: all_ok = False
                for raw_ln in (res.stdout or "").splitlines():
                    if not (m := _TRACE_LINE_RE.match(raw_ln.strip())): continue
                    try: t_ms = float(m.group(2)) if m.group(2) else 0.0
                    except ValueError: t_ms = 0.0
                    t_files: dict[str, set[int]] = {}
                    for rk in m.group(3).split(","):
                        if (rk := rk.strip()).isdigit() and (mp := key_to_file_line.get(int(rk))) is not None: t_files.setdefault(mp[0], set()).add(mp[1])
                    traced_tests.append({"idx": int(m.group(1)), "name": m.group(5), "ms": round(t_ms, 3), "files": {f: sorted(lns) for f, lns in t_files.items() if lns}})
                if cf.is_file():
                    got_cov = True
                    with suppress(OSError):
                        for sn, lmap in coverage_mod.parse(cf).items():
                            if (sr := _resolve_probe_cov_rel(sn, pdir, work_root, root)) is not None:
                                merged_hits.setdefault(sr, set()).update(ln for ln, hit in lmap.items() if hit)
            return (spec, {"ms": max(0, int(round((time.monotonic() - started) * 1000))), "ok": all_ok, "cov_files": {sr: sorted(lns) for sr, lns in merged_hits.items() if lns}, "tests": traced_tests}) if (got_cov or traced_tests) else (spec, None)
        finally:
            shutil.rmtree(pdir, ignore_errors=True)

    return {sp: res for sp, res in (fut.result() for fut in [pool.submit(probe_one, i, s) for i, s in enumerate(specs_to_probe)]) if res is not None}


def _pack_adaptive_batches(mutants: list[Mutant], est_ms_by_id: dict[int, float], worker_count: int, total_ready: int, target_ms: float = TARGET_BATCH_MS, max_batch: int = BATCH_SIZE, survival_weight: float = EXPECTED_SURVIVAL_WEIGHT, weight_by_id: dict[int, float] | None = None) -> list[tuple[list[Mutant], float]]:
    if not mutants: return []
    weights = [max(1.0, float(est_ms_by_id.get(m.id, 10.0)) * (weight_by_id.get(m.id, survival_weight) if weight_by_id is not None else survival_weight)) for m in mutants]
    eff_workers = max(1, min(worker_count, int(sum(weights) // PROCESS_BOOT_MS) + 1))
    dyn_max = max(1, min(max_batch, (max(1, len(mutants)) + eff_workers - 1) // eff_workers))
    batches, cur, cur_ms = [], [], 0.0
    for m, m_ms in zip(mutants, weights):
        if cur and (len(cur) >= dyn_max or cur_ms + m_ms > target_ms): batches.append((cur, cur_ms)); cur, cur_ms = [], 0.0
        cur.append(m); cur_ms += m_ms
    if cur: batches.append((cur, cur_ms))
    return batches


@dataclass(slots=True)
class _MutateSettings:
    cfg: config_mod.Config; cache_mode: str; codegen: bool; benign_calls: list[str]; cosmetic_props: list[str]; operators: tuple[str, ...]
    source_prefixes: list[str]; include: list[str]; exclude: list[str]; explicit_timeout: bool; timeout_sec: float; minimum: float | int | None
    max_mutants: int | None; jobs: int; specs_map: dict[str, str]; program_args: list[str]; no_cache: bool


def _resolve_mutate_settings(args) -> _MutateSettings:
    cfg = config_mod.from_args(args)
    table, cov_table = cfg.table("mutate"), cfg.table("coverage")
    raw_cm = table.get("cache", "scoped")
    cache_mode = "strict" if getattr(args, "strict_cache", False) else (str(raw_cm).strip().lower() or "scoped")
    if cache_mode not in ("scoped", "strict"): raise SertError(f"mutate: invalid [mutate].cache={raw_cm!r} (expected 'scoped' or 'strict')")
    raw_ops = args.operators or table.get("operators")
    ops = tuple(op.strip() for op in raw_ops.split(",") if op.strip()) if isinstance(raw_ops, str) else (tuple(str(op).strip() for op in raw_ops if str(op).strip()) if isinstance(raw_ops, list) else ALL_OPERATORS)
    if bad := [op for op in ops if op not in ALL_OPERATORS]: raise SertError(f"mutate: unknown operators {', '.join(bad)} (expected {', '.join(ALL_OPERATORS)})")
    src_raw, max_raw = as_list(table.get("include")) or as_list(cov_table.get("include")) or ["src"], (args.max_mutants if args.max_mutants is not None else table.get("max_mutants"))
    return _MutateSettings(
        cfg=cfg, cache_mode=cache_mode, codegen=bool(table.get("codegen", cfg.get("test.codegen", True))),
        benign_calls=[str(p) for p in as_list(table.get("benign_calls"))], cosmetic_props=[str(p) for p in as_list(table.get("cosmetic_props"))],
        operators=ops, source_prefixes=[coverage_mod.norm(str(p)).rstrip("/") for p in src_raw], include=[coverage_mod.norm(str(p)).rstrip("/") for p in (args.paths or src_raw)],
        exclude=[coverage_mod.norm(str(p)).rstrip("/") for p in as_list(table.get("exclude"))], explicit_timeout=args.timeout is not None or "timeout" in table,
        timeout_sec=float(args.timeout if args.timeout is not None else table.get("timeout", DEFAULT_TIMEOUT)), minimum=args.min if args.min is not None else table.get("min"),
        max_mutants=int(max_raw) if max_raw is not None else None, jobs=int(args.jobs if args.jobs is not None else (table.get("jobs") or os.cpu_count() or 4)),
        specs_map=table.get("specs") if isinstance(table.get("specs"), dict) else {}, program_args=[str(a) for a in (getattr(args, "program_args", None) or [])], no_cache=bool(getattr(args, "no_cache", False)),
    )


def _prepare_baseline_coverage(settings: _MutateSettings, args, entries: list[str], runner: str, cov_files) -> dict[str, dict[int, bool]]:
    cfg = settings.cfg
    cov_path = coverage_mod.output_path(cfg, cfg.root, args.coverage_file)
    if not cov_path.is_file():
        if args.no_coverage_run: raise SertError(f"mutate: cannot read {cov_path}: file not found")
        cov_path.parent.mkdir(parents=True, exist_ok=True)
        run_cov = coverage_mod.output_path(cfg, cfg.root)
        prior = run_cov.read_bytes() if (cov_path != run_cov and run_cov.is_file()) else None
        try:
            base = run_mod.run_entries(cfg, entries, runner=runner, coverage=True, echo=False, markers=False, program_args=settings.program_args)
            if base.status != 0:
                detail = "\n".join(r.output.strip() for r in base.entries if r.code != 0 and r.output.strip())
                raise SertError(f"mutate: the baseline `sert run --coverage` failed (status {base.status}); the unmutated suite must pass before mutants can be scored" + (f"\n{detail[-4000:]}" if detail else ""))
            if cov_path != run_cov and run_cov.is_file(): cov_path.write_text(run_cov.read_text(encoding="utf-8", errors="replace"), encoding="utf-8")
        finally:
            if cov_path != run_cov:
                if prior is not None: run_cov.write_bytes(prior)
                elif run_cov.is_file(): run_cov.unlink()
        if not cov_path.is_file(): raise SertError(f"mutate: baseline `sert run --coverage` did not produce {cov_path.name}")
    if cov_files is not None: return root_relative_coverage(cov_files, cfg.root)
    try: return root_relative_coverage(coverage_mod.parse(cov_path), cfg.root)
    except OSError as err: raise SertError(f"mutate: cannot read {cov_path}: {err}")


def _prune_deleted_specs(specs_dict: dict, root: Path) -> bool:
    dead = [k for k in list(specs_dict) if not (root / graph._norm_rel(k, root)).is_file()]
    for k in dead: del specs_dict[k]
    return bool(dead)


def _resolve_trace_and_coverage_maps(cfg, work_root, luau_bin, entries, staged_tasks, all_mutants, pool, *, runner, timeout_sec, codegen, program_args, dep_graph):
    all_specs = graph.discover_specs(cfg.root, cfg)
    dep_graph = graph.build_graph(cfg.root, cfg) if dep_graph is None else dep_graph
    cov_map, trace_path, sha_memo = graph.load_coverage_map(cfg.root), cfg.root / TRACE_MAP_FILE, {}
    trace_map, all_specs_norm = _load_trace_map(trace_path), [graph._norm_rel(s, cfg.root) for s in all_specs]
    norm_specs = lambda d: {graph._norm_rel(k, cfg.root): v for k, v in (d.get("specs") or {}).items() if isinstance(v, dict)}
    specs_cov, trace_specs = norm_specs(cov_map), norm_specs(trace_map)
    tokens_by_file = {fm[0].file: _normalized_tokens_digest(src) for _sp, _stp, src, _inst, fm in staged_tasks if fm}
    instr_lines, key_to_fl = {}, {}
    for m in all_mutants:
        mn = graph._norm_rel(m.file, cfg.root)
        instr_lines.setdefault(mn, set()).add(m.line); key_to_fl[m.line_key] = (mn, m.line)
    trace_sig = {graph._norm_rel(fm[0].file, cfg.root): _file_trace_sig(tokens_by_file[fm[0].file], instr_lines.get(graph._norm_rel(fm[0].file, cfg.root), set())) for _sp, _stp, _s, _i, fm in staged_tasks if fm}
    uses_fover, has_unfilt = any(isinstance(m.spec_filter, str) and m.spec_filter.startswith("@file=") for m in all_mutants), any(m.spec_filter is None for m in all_mutants)
    probed: dict[str, dict[str, object]] = {}

    if runner == "luau" and all_specs_norm and (len(all_specs_norm) > 1 or bool(cfg.get("test.specs")) or any(".spec." in s for s in all_specs_norm)) and (has_unfilt or uses_fover or len(all_specs_norm) == 1):
        ms_cov, ms_tr = cov_map.setdefault("specs", {}), trace_map.setdefault("specs", {})
        c_del, t_del = _prune_deleted_specs(ms_cov, cfg.root), _prune_deleted_specs(ms_tr, cfg.root)
        if c_del: specs_cov = norm_specs(cov_map)
        if t_del: trace_specs = norm_specs(trace_map)
        cset = {s for m in all_mutants if isinstance(m.spec_filter, str) and m.spec_filter.startswith("@file=") for s in _specs_for_file_filter(m.spec_filter, all_specs_norm)}
        cand_specs = all_specs_norm if (has_unfilt or len(all_specs_norm) == 1 or not cset) else [s for s in all_specs_norm if s in cset]
        stale = []
        for s in cand_specs:
            if _is_preseeded_exact(ce := specs_cov.get(s)): continue
            ssha = _file_sha256_cached(cfg.root, s, sha_memo)
            if not isinstance(ce, dict) or ce.get("exact") is False or ce.get("sha256") != ssha or ce.get("deps_sha256") != (dsha := _spec_deps_digest(cfg.root, s, ce.get("files"), dep_graph, sha_memo)):
                stale.append(s); continue
            te = trace_specs.get(s)
            cnorms = {graph._norm_rel(rf, cfg.root) for rf in (ce.get("files") or ())} if isinstance(ce.get("files"), dict) else set()
            if not isinstance(te, dict) or te.get("sha256") != ssha or te.get("deps_sha256") != dsha or not isinstance(te.get("files"), dict) or not isinstance(te.get("tests"), list) or any(tn in cnorms and te["files"].get(tn) != tsig for tn, tsig in trace_sig.items()):
                stale.append(s)
        if stale:
            probed = _collect_per_spec_trace(cfg.root, work_root, luau_bin, entries, stale, pool, timeout_sec, codegen, program_args, key_to_fl)
            for s, pdata in probed.items():
                ms, cfmap = int(pdata["ms"]), pdata["cov_files"]  # type: ignore[arg-type,assignment]
                ssha, dsha = _file_sha256_cached(cfg.root, s, sha_memo), _spec_deps_digest(cfg.root, s, cfmap, dep_graph, sha_memo)
                ms_cov[s] = {"ms": ms, "sha256": ssha, "deps_sha256": dsha, "files": cfmap}
                old_t, new_ts = trace_specs.get(s), list(pdata["tests"])  # type: ignore[arg-type]
                if isinstance(old_t, dict) and old_t.get("sha256") == ssha and old_t.get("deps_sha256") == dsha and isinstance(old_t.get("files"), dict) and isinstance(old_t.get("tests"), list):
                    mfiles, old_by = {**old_t["files"], **trace_sig}, {(t.get("idx"), t.get("name")): dict(t) for t in old_t["tests"] if isinstance(t, dict)}
                    mtests = [{**nt, "files": {**{fk: fv for fk, fv in pt["files"].items() if fk not in trace_sig}, **(nt.get("files") or {})}} if (pt := old_by.get((nt.get("idx"), nt.get("name")))) and isinstance(pt.get("files"), dict) else nt for nt in new_ts]
                else: mfiles, mtests = dict(trace_sig), new_ts
                ms_tr[s] = {"ms": ms, "sha256": ssha, "deps_sha256": dsha, "files": mfiles, "tests": mtests}
            specs_cov, trace_specs = norm_specs(cov_map), norm_specs(trace_map)
        if probed or c_del: graph.save_coverage_map(cfg.root, cov_map)
        if probed or t_del: _save_trace_map(trace_path, trace_map)

    has_ver_exact, exact_idx = len(all_specs_norm) > 1 and all(_is_verified_cov(specs_cov.get(s)) for s in all_specs_norm), {}
    for s in sorted((s for s in all_specs_norm if _is_verified_cov(specs_cov.get(s))), key=lambda s: (int(specs_cov[s]["ms"]) if isinstance(specs_cov[s].get("ms"), (int, float)) and not isinstance(specs_cov[s].get("ms"), bool) else sys.maxsize, s)):
        if isinstance(fm := specs_cov[s].get("files"), dict):
            for rs, hl in fm.items():
                if isinstance(hl, list):
                    sn = graph._norm_rel(rs, cfg.root)
                    for ln in hl: exact_idx.setdefault((sn, ln), []).append(s)

    trace_hits, spec_tcounts = {}, {}
    for s, te in trace_specs.items():
        if not isinstance(tl := te.get("tests"), list) or not isinstance(tf := te.get("files"), dict) or not (traced_t := {f for f, sig in trace_sig.items() if tf.get(f) == sig}): continue
        spec_tcounts[s] = len(tl)
        for tr in tl:
            if isinstance(tr, dict) and isinstance(tr.get("idx"), int) and isinstance(fh := tr.get("files"), dict):
                ti, tn, tms = int(tr["idx"]), str(tr.get("name", "")), float(tr.get("ms", 0.0) or 0.0)
                for fr, hl in fh.items():
                    if fr in traced_t and isinstance(hl, list):
                        for ln in hl: trace_hits.setdefault((s, fr, int(ln)), []).append((ti, tn, tms))

    lcov_cache, allow_cache = {}, {}
    if all_specs:
        for m in all_mutants:
            mn = graph._norm_rel(m.file, cfg.root)
            if m.spec_filter is None:
                if (ck := (m.file, m.line)) not in lcov_cache:
                    lcov_cache[ck] = tuple(eh) if (has_ver_exact and (eh := exact_idx.get((mn, m.line)))) else tuple(graph.covering_specs_for_line(cfg.root, cfg, m.file, m.line, all_specs, cov_map=cov_map, dep_graph=dep_graph))
                m.covering_specs = lcov_cache[ck]
            elif m.spec_filter.startswith("@file="):
                if (at := allow_cache.get(m.spec_filter)) is None:
                    al = _specs_for_file_filter(m.spec_filter, all_specs_norm)
                    at = allow_cache[m.spec_filter] = (al, set(al), len(all_specs_norm) > 1 and bool(al) and all(_is_verified_cov(specs_cov.get(s)) for s in al))
                al, aset, aver = at
                if aver and al:
                    eh = exact_idx.get((mn, m.line)) or []
                    m.covering_specs, m.spec_filter = tuple([s for s in eh if s in aset] or eh or al), None
    return all_specs, all_specs_norm, dep_graph, specs_cov, probed, trace_hits, spec_tcounts, tokens_by_file, sha_memo


def _filter_mutant_cache(settings, runner, entries, all_specs, all_specs_norm, dep_graph, specs_cov, trace_hits, tokens_by_file, sha_memo, all_mutants):
    cfg = settings.cfg
    cache_path, dep_memo, cache_keys, uncached, cached_count = cfg.root / CACHE_FILE, {}, {}, [], 0
    cache_entries, fallback = _load_mutant_cache(cache_path), (sorted(all_specs) if all_specs else list(entries))
    env_hash, m_floor = _mutate_env_hash(cfg, runner, settings.codegen, settings.program_args, all_specs, sha_memo), (settings.timeout_sec if settings.explicit_timeout else min(settings.timeout_sec, MIN_MUTANT_TIMEOUT))
    for m in all_mutants:
        mn = graph._norm_rel(m.file, cfg.root)
        base_refs = list(m.covering_specs) if m.covering_specs else (_specs_for_file_filter(m.spec_filter, all_specs_norm) or fallback)
        if (spec_refs := dep_memo.get(mk := (m.file, tuple(base_refs), settings.cache_mode))) is None:
            rset = set(base_refs)
            for s in base_refs:
                sn = graph._norm_rel(s, cfg.root)
                if settings.cache_mode == "strict":
                    rset.update(d for d in dep_graph.dependencies(sn, transitive=True) if d != mn and (cfg.root / d).is_file())
                    if isinstance(se := specs_cov.get(sn), dict) and isinstance(fm := se.get("files"), dict):
                        rset.update(sr for rf in fm if (sr := graph._norm_rel(rf, cfg.root)) != mn and (cfg.root / sr).is_file())
                else: rset.update(_test_only_deps(sn, dep_graph, settings.source_prefixes, settings.exclude, cfg.root))
            if settings.cache_mode != "strict": rset.update(d for d in dep_graph.dependencies(mn, transitive=True) if d != mn and not d.startswith(".sert/") and (cfg.root / d).is_file())
            rset.discard(mn); spec_refs = dep_memo[mk] = sorted(rset)
        shashes = [(s, _file_sha256_cached(cfg.root, s, sha_memo)) for s in spec_refs]
        extra_trace = ([(sn, sorted({nm for _i, nm, _ms in hits})) for sn in sorted({graph._norm_rel(r, cfg.root) for r in base_refs}) if (hits := trace_hits.get((sn, mn, m.line)))] or None) if not m.top_level else None
        ckey = _mutant_cache_key(tokens_by_file[m.file], m, shashes, VERSION, cache_mode=settings.cache_mode, extra=extra_trace, env_hash=env_hash)
        cache_keys[m.id] = ckey
        cstat = None if settings.no_cache else cache_entries.get(ckey)
        if cstat in ("KILLED", "SURVIVED"):
            m.status = cstat; cached_count += 1; cache_entries[ckey] = cache_entries.pop(ckey)
        elif isinstance(cstat, str) and (ct := _parse_cached_timeout(cstat)) is not None and ((not settings.explicit_timeout and ct >= m_floor - 1e-6) or ct >= settings.timeout_sec - 1e-6):
            m.status = "TIMEOUT"; cached_count += 1; cache_entries[ckey] = cache_entries.pop(ckey)
        else: uncached.append(m)
    return cache_path, cache_entries, cache_keys, cached_count, uncached, m_floor


_RouteKey = tuple[str, tuple[str, ...], str | None]


class _MutantBatchDispatcher:
    def __init__(self, settings, work_root, luau_bin, runner, entries, all_specs, all_specs_norm, dep_graph, specs_cov, probed, trace_hits, spec_tcounts, uncached, mutant_floor, pool) -> None:
        self.s, self.work_root, self.luau_bin, self.runner, self.entries = settings, work_root, luau_bin, runner, entries
        self.all_specs, self.all_specs_norm, self.dep_graph, self.specs_cov, self.trace_hits, self.spec_tcounts, self.uncached, self.mutant_floor, self.pool = all_specs, all_specs_norm, dep_graph, specs_cov, trace_hits, spec_tcounts, uncached, mutant_floor, pool
        self.workers, self.baselines, self.eff_timeout, self.orig_filt, self.stages, self.stage_idx, self.ready, self.pending = max(1, settings.jobs), {}, {}, {m.id: m.spec_filter for m in uncached}, {}, {m.id: 0 for m in uncached}, {}, {}
        self.max_in_flight = 1 if self.workers == 1 else self.workers * 2
        if not settings.explicit_timeout:
            for src_map, check_ok in ((probed, True), (specs_cov, False)):
                for s, d in src_map.items():
                    if (check_ok and not d.get("ok")) or (not check_ok and not _is_verified_cov(d)) or not isinstance(ms_v := d.get("ms"), (int, float)) or isinstance(ms_v, bool): continue
                    el = (float(ms_v) / 1000.0) * COV_OVERHEAD_FACTOR
                    for key in ([("", s)] if s in entries else [(f"@file={s}", e) for e in entries]):
                        if check_ok: self.baselines[key] = el
                        else: self.baselines.setdefault(key, el)
        self._build_stages()
        for m in uncached: self.ready.setdefault(self.stages[m.id][0], []).append(m)

    def _stage_cost(self, spec: str, m: Mutant, mn: str) -> float:
        if not m.top_level and (hits := self.trace_hits.get((spec, mn, m.line))):
            seen = set(); return sum(max(1.0, tms) for ti, _, tms in hits if ti not in seen and not seen.add(ti))
        return float(e.get("ms", 1e9) or 1e9) if isinstance(e := self.specs_cov.get(spec), dict) else 1e9

    def _build_stages(self) -> None:
        root, etup, single_cache = self.s.cfg.root, tuple(self.entries), {}
        for m in self.uncached:
            if m.spec_filter is not None or not m.covering_specs:
                if (f := m.spec_filter or "") not in single_cache:
                    single_cache[f] = self.all_specs_norm[0] if (m.spec_filter is None and len(self.all_specs_norm) == 1) else (mt[0] if f.startswith("@file=") and len(mt := _specs_for_file_filter(f, self.all_specs_norm)) == 1 else None)
                self.stages[m.id] = [(f, etup, single_cache[f])]; continue
            plan = _prioritize_route_specs(m.file, m.covering_specs, self.dep_graph, root, specs_cov=self.specs_cov)
            if len(plan) > 2 and self.trace_hits:
                mn = graph._norm_rel(m.file, root)
                plan = (plan[0],) + tuple(sp for _, _, sp in sorted((self._stage_cost(s, m, mn), i, s) for i, s in enumerate(plan[1:])))
            max_ind = MAX_TRACE_INDIVIDUAL_STAGES if any(s in self.spec_tcounts for s in plan) else MAX_INDIVIDUAL_ROUTE_STAGES
            ms: list[_RouteKey] = [("" if s in etup else f"@file={s}", (s,) if s in etup else etup, s) for s in plan[:max_ind]]
            if tail := plan[max_ind:]:
                if len(tail) == 1: s = tail[0]; ms.append(("" if s in etup else f"@file={s}", (s,) if s in etup else etup, s))
                elif all(s in etup for s in tail): ms.append(("", tuple(tail), None))
                elif not any(s in etup for s in tail): ms.append(("" if (len(tail) >= 8 and len(tail) * 2 >= len(self.all_specs)) else f"@file={','.join(tail)}", etup, None))
                else: ms.append(("", etup, None))
            self.stages[m.id] = ms

    def _ensure_baselines(self, pairs: set[tuple[str, str]]) -> None:
        if missing := sorted(p for p in pairs if p not in self.baselines):
            for k, fut in {(f, e): self.pool.submit(baseline_run, self.runner, self.luau_bin, e, f or None, self.work_root, self.s.timeout_sec, self.s.codegen, self.s.program_args, enforce_limit=self.s.explicit_timeout) for f, e in missing}.items():
                self.baselines[k] = fut.result()

    def _timeout_for(self, filt: str, s_entries) -> float:
        return max(self.mutant_floor, BASELINE_FACTOR * max((self.baselines.get((filt, e), 0.0) for e in s_entries), default=0.0))

    def _tests_for_stage(self, m: Mutant, single_spec: str | None) -> tuple[tuple[int, ...] | None, float]:
        if single_spec is None: return None, 0.0
        fb = max(1.0, float(e.get("ms", 10.0) or 10.0) if isinstance(e := self.specs_cov.get(single_spec), dict) else 10.0)
        if m.top_level or not (hits := self.trace_hits.get((single_spec, graph._norm_rel(m.file, self.s.cfg.root), m.line))): return None, fb
        seen, order, est = set(), [], 0.0
        for ti, _, tms in sorted(hits, key=lambda it: (it[2], it[0])):
            if ti not in seen: seen.add(ti); order.append(ti); est += max(1.0, tms)
        return (None, max(1.0, est)) if (self.spec_tcounts.get(single_spec, 0) <= 1 and len(order) <= 1) else (tuple(order), max(1.0, est))

    def _advance(self, m: Mutant) -> None:
        m.spec_filter = self.orig_filt[m.id]
        if m.status == "SURVIVED" and (nxt := self.stage_idx[m.id] + 1) < len(self.stages[m.id]):
            self.stage_idx[m.id] = nxt; self.ready.setdefault(self.stages[m.id][nxt], []).append(m)

    def _submit_ready(self) -> None:
        if (slots := self.max_in_flight - len(self.pending)) <= 0 or not self.ready: return
        self._ensure_baselines({(rk[0], e) for rk in self.ready for e in rk[1]})
        total_ready, cands = sum(len(ms) for ms in self.ready.values()), []
        for rk, muts in self.ready.items():
            sf, se, sspec = rk
            est_map, mt_all, def_ms = {}, {}, max(10.0, (self._timeout_for(sf, se) / BASELINE_FACTOR) * 1000.0)
            for m in muts:
                tidx, ems = self._tests_for_stage(m, sspec)
                est_map[m.id] = ems if ems > 0 else def_ms
                if tidx is not None: mt_all[m.id] = tidx
            cands.extend((est_map[tm.id], 1, rk, [tm], None, est_map) for tm in muts if tm.top_level)
            if normal := [m for m in muts if not m.top_level]:
                wmap = {m.id: (EXPECTED_SURVIVAL_WEIGHT if self.stage_idx[m.id] == 0 else LATE_STAGE_SURVIVAL_WEIGHT) for m in normal}
                cands.extend((cms, len(ch), rk, ch, {m.id: mt_all[m.id] for m in ch if m.id in mt_all} or None, est_map) for ch, cms in _pack_adaptive_batches(normal, est_map, self.workers, total_ready, weight_by_id=wmap))
        cands.sort(key=lambda it: (-it[0], -it[1], it[2]))
        sub_ids: dict[_RouteKey, set[int]] = {}
        for _, _, rk, ch, cmt, est_map in cands[:slots]:
            sf, se, _ = rk
            st = self._timeout_for(sf, se)
            ft = max(self.mutant_floor, min(st, BASELINE_FACTOR * (max(est_map[m.id] for m in ch) / 1000.0) * COV_OVERHEAD_FACTOR)) if (not self.s.explicit_timeout and cmt and len(cmt) == len(ch)) else st
            use_defer = len(se) == 1
            for m in ch: m.spec_filter = sf or None; self.eff_timeout[m.id] = ft
            sub_ids.setdefault(rk, set()).update(m.id for m in ch)
            self.pending[self.pool.submit(_evaluate_mutant_batch, ch, self.work_root, self.runner, self.luau_bin, list(se), ft, self.s.codegen, self.s.program_args, use_defer, **({"mutant_tests": cmt} if cmt else {}))] = ("batch", ch, rk, ft, use_defer, cmt)
        for rk, ids in sub_ids.items():
            if rem := [m for m in self.ready[rk] if m.id not in ids]: self.ready[rk] = rem
            else: del self.ready[rk]

    def _submit_one(self, m: Mutant, rk: _RouteKey, sf: str, sel: list[str], ft: float, bmt, *, retry: bool = True) -> None:
        m.spec_filter, mmt = (sf or None), ({m.id: bmt[m.id]} if bmt and m.id in bmt else None)
        self.pending[self.pool.submit(lambda: setattr(m, "status", _evaluate_one_mutant(m, self.work_root, self.runner, self.luau_bin, sel, ft, self.s.codegen, self.s.program_args, retry_on_timeout=retry, mutant_tests=mmt)))] = ("single", m, rk)

    def run(self) -> dict[int, float]:
        try:
            self._submit_ready()
            while self.pending:
                done, _ = wait(self.pending, return_when=FIRST_COMPLETED)
                for fut in done:
                    task = self.pending.pop(fut)
                    if task[0] == "single": fut.result(); self._advance(task[1]); continue
                    _, batch, rk, ft, use_defer, bmt = task
                    res = fut.result()
                    head, tail = res if isinstance(res, tuple) and len(res) == 2 else (None, [])
                    def_ids = ({head.id} if head is not None else set()) | {tm.id for tm in tail}
                    for m in batch:
                        if m.id not in def_ids: self._advance(m)
                    sf, sel = rk[0], list(rk[1])
                    if head is not None: self._submit_one(head, rk, sf, sel, ft, bmt, retry=False)
                    if len(tail) == 1: self._submit_one(tail[0], rk, sf, sel, ft, bmt)
                    elif len(tail) > 1:
                        for tm in tail: tm.spec_filter = sf or None
                        tmt = {tm.id: bmt[tm.id] for tm in tail if bmt and tm.id in bmt} or None
                        self.pending[self.pool.submit(_evaluate_mutant_batch, tail, self.work_root, self.runner, self.luau_bin, sel, ft, self.s.codegen, self.s.program_args, use_defer, **({"mutant_tests": tmt} if tmt else {}))] = ("batch", tail, rk, ft, use_defer, tmt)
                self._submit_ready()
        finally:
            for m in self.uncached: m.spec_filter = self.orig_filt[m.id]
        return self.eff_timeout


def _report_mutate_results(settings: _MutateSettings, all_mutants: list[Mutant], cached_count: int, fmt: str) -> int:
    cfg, minimum = settings.cfg, settings.minimum
    score = summarize(all_mutants, out=(sys.stderr if fmt == "human" else io.StringIO()), root=cfg.root)
    below = minimum is not None and score < float(minimum)
    code = FAILED if below else 0
    if fmt == "human":
        print(f"{score:.1f}")
        if below: print(f"mutate: {score:.1f}% is below the {float(minimum):g}% floor", file=sys.stderr)
        if on_github_actions():
            lvl = "error" if below else "warning"
            for m in [x for x in all_mutants if x.status == "SURVIVED"][:25]: annotate(lvl, f"[{m.op}] `{m.original}` -> `{m.mutated}` survived", file=m.file, line=m.line, title="sert mutate")
            if below: annotate("error", f"mutate: {score:.1f}% is below the {float(minimum):g}% floor", title="sert mutate")
    elif fmt == "agent":
        print(agent.format_mutate_agent(all_mutants, root=cfg.root, minimum=(float(minimum) if minimum is not None else None)))
    else:
        killed, timed_out, survived = sum(1 for m in all_mutants if m.status in DETECTED), sum(1 for m in all_mutants if m.status == "TIMEOUT"), [m for m in all_mutants if m.status == "SURVIVED"]
        print(agent.json_dumps_compact(agent.json_envelope("mutate", "failed" if below else "ok", summary={"score": round(score, 2), "total": len(all_mutants), "killed": killed, "survived": len(survived), "timeout": timed_out, "cached": cached_count}, data={"cached": cached_count, "survived": [{"id": m.id, "file": m.file, "line": m.line, "op": m.op, "original": m.original, "mutated": m.mutated, "covering_specs": list(m.covering_specs)} for m in survived]}, errors=[f"mutate: {score:.1f}% is below the {float(minimum):g}% floor"] if below else [], exit_code=code)))
    return code


def main(args, *, skip_fetch: bool = False, diff_lines: dict[str, set[int]] | None = None, cov_files=None, dep_graph=None) -> int:
    fmt, settings = agent.output_format(args), _resolve_mutate_settings(args)
    cfg = settings.cfg
    if not skip_fetch: fetch.refresh_overrides(cfg); fetch.ensure_fetched(cfg)
    cov_path = coverage_mod.output_path(cfg, cfg.root, args.coverage_file)
    if args.no_coverage_run and not cov_path.is_file(): raise SertError(f"mutate: cannot read {cov_path}: file not found")
    entries, runner = run_mod.resolve_entries(cfg), run_mod.runner_of(cfg, coverage=(not cov_path.is_file() and not args.no_coverage_run))
    for entry in entries:
        if not (cfg.root / entry).is_file(): raise SertError(f"[test].entries: {entry} not found")
    if stage_spec := cfg.get("test.stage"): run_mod.stage_project(cfg, str(stage_spec))
    luau_bin = run_mod.luau_command(cfg.root, runner)
    if os.sep in luau_bin or (os.altsep and os.altsep in luau_bin): luau_bin = os.path.abspath(luau_bin)

    resolved_cov = _prepare_baseline_coverage(settings, args, entries, runner, cov_files)
    if diff_rev := getattr(args, "diff", None):
        resolved_cov = coverage_mod.filter_diff_files(resolved_cov, coverage_mod.git_diff_lines(cfg.root, str(diff_rev)) if diff_lines is None else diff_lines)
    chosen = coverage_mod.chosen_files(resolved_cov, settings.include, settings.exclude)
    target_files = [rel for rel in sorted(chosen) if not rel.endswith("core/mutant.luau") and (cfg.root / rel).is_file() and any(chosen[rel].values())]
    if not target_files:
        if diff_rev:
            if fmt == "json": print(agent.json_dumps_compact(agent.json_envelope("mutate", "ok", summary={"score": 100.0, "total": 0, "killed": 0, "survived": 0, "timeout": 0, "cached": 0}, data={"mutants": [], "skipped": True, "reason": "no covered lines modified in diff"}, exit_code=0)))
            elif fmt == "agent": print("OK mutation_score=100.0% killed=0 survived=0 timeout=0 uncovered=0 total=0")
            else: print("mutate: no covered lines modified in diff; skipping")
            return 0
        hint = f" (note: {cov_path.name} may be stale — run `{config_mod.command('run --coverage')}` or omit --no-coverage-run)" if args.no_coverage_run else ""
        raise SertError(f"mutate: no covered files under {', '.join(settings.include)}{hint}")

    wrap_staged, all_mutants, next_id, work_root = bool(stage_spec), [], 1, build_overlay(cfg.root, set(target_files))
    stage_dir = (work_root / ".sert/stage/lexical") if stage_spec else work_root
    prev_sig = signal.signal(signal.SIGTERM, interrupt) if threading.current_thread() is threading.main_thread() else None
    try:
        srcs = {r: (cfg.root / r).read_text(encoding="utf-8", errors="replace") for r in target_files}
        ast_by_rel, staged_tasks = ouro_ast.extract_batch("mutate", srcs, luau_bin=luau_bin, runner=runner), []
        for rel in target_files:
            sp = _guard_inside(work_root, work_root / rel)
            if settings.max_mutants is not None and next_id - 1 >= settings.max_mutants:
                if not sp.exists(): _link_file(cfg.root / rel, sp)
                continue
            rem = (settings.max_mutants - (next_id - 1)) if settings.max_mutants is not None else None
            inst, fmuts = instrument_source(srcs[rel], resolved_cov[rel], file_path=rel, start_id=next_id, operators=settings.operators, max_mutants=rem, spec_filter=resolve_spec_filter(rel, settings.specs_map), benign_calls=settings.benign_calls, cosmetic_props=settings.cosmetic_props, ast_data=ast_by_rel.get(rel), luau_bin=luau_bin, runner=runner)
            if not fmuts:
                if not sp.exists(): _link_file(cfg.root / rel, sp)
                continue
            staged_tasks.append((sp, _guard_inside(work_root, stage_dir / rel), srcs[rel], inst, fmuts))
            next_id = fmuts[-1].id + 1
        for sp, _, src, _, _ in staged_tasks:
            if not sp.exists(): _write_unlinked(sp, src)
        retarget_luaurc_aliases(cfg.root, work_root)

        pool = ThreadPoolExecutor(max_workers=max(1, settings.jobs))
        try:
            ekw = {"runner": runner} if runner != "luau" else {}
            compiled = [compile_and_stage_file(luau_bin, staged_tasks[0][2], staged_tasks[0][3], staged_tasks[0][4], staged_tasks[0][1], wrap=wrap_staged, **ekw)] if len(staged_tasks) == 1 else [f.result() for f in [pool.submit(compile_and_stage_file, luau_bin, src, inst, fmuts, stp, wrap=wrap_staged, **ekw) for _, stp, src, inst, fmuts in staged_tasks]]
            for (sp, _, src, inst, fmuts), valid in zip(staged_tasks, compiled):
                if wrap_staged and valid:
                    _write_unlinked(_guard_inside(work_root, sp), _direct_source(inst if len(valid) == len(fmuts) else _apply_span_set(src.split("\n"), inst.split("\n"), _merge_mutant_spans(valid))))
                all_mutants.extend(valid)
            if not all_mutants:
                hint = f" (coverage in {cov_path.name} may be stale — re-run `{config_mod.command('run --coverage')}`)" if args.no_coverage_run else ""
                raise SertError(f"mutate: no mutable covered statements found under {', '.join(settings.include)}{hint}")

            all_specs, all_specs_norm, dep_graph, specs_cov, probed, trace_hits, spec_tcounts, tokens_by_file, sha_memo = _resolve_trace_and_coverage_maps(cfg, work_root, luau_bin, entries, staged_tasks, all_mutants, pool, runner=runner, timeout_sec=settings.timeout_sec, codegen=settings.codegen, program_args=settings.program_args, dep_graph=dep_graph)
            cache_path, cache_entries, cache_keys, cached_count, uncached, m_floor = _filter_mutant_cache(settings, runner, entries, all_specs, all_specs_norm, dep_graph, specs_cov, trace_hits, tokens_by_file, sha_memo, all_mutants)
            if uncached:
                eff_to = _MutantBatchDispatcher(settings, work_root, luau_bin, runner, entries, all_specs, all_specs_norm, dep_graph, specs_cov, probed, trace_hits, spec_tcounts, uncached, m_floor, pool).run()
                for m in uncached:
                    if (ck := cache_keys.get(m.id)) is None: continue
                    if m.status in ("KILLED", "SURVIVED"): cache_entries[ck] = m.status
                    elif m.status == "TIMEOUT": cache_entries[ck] = f"TIMEOUT:{eff_to.get(m.id, settings.timeout_sec):.2f}"
                _save_mutant_cache(cache_path, cache_entries)
        except BaseException:
            _kill_active_procs(); pool.shutdown(wait=True, cancel_futures=True); raise
        else:
            pool.shutdown(wait=True)
    finally:
        if prev_sig is not None: signal.signal(signal.SIGTERM, prev_sig)
        shutil.rmtree(work_root, ignore_errors=True)
    return _report_mutate_results(settings, all_mutants, cached_count, fmt)


cmd_mutate = main
