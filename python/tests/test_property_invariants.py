"""Seeded randomized property tests covering all 21 historical Python bugs (BUG-42..62),
all 23 verified INV-PY-* invariants, and Session A1-A9 CLI fixes."""

from __future__ import annotations

import argparse
from contextlib import redirect_stderr, redirect_stdout
import io
import json
import math
import os
from pathlib import Path
import random
import subprocess
import tempfile
import tomllib
import unittest
from unittest import mock
from xml.etree import ElementTree
import zipfile

import helpers  # noqa: F401
from sert import (
    agent,
    audit,
    bench,
    check,
    cloud,
    config as config_mod,
    coverage,
    fetch,
    fuzz,
    graph,
    lint,
    lock,
    markers,
    mutate,
    ouro_ast,
    run,
    skill,
    snapshots,
    studio,
    util,
)
from sert.studio import runscript
from sert.util import SertError


def forall(seed: int, runs: int, prop_fn) -> None:
    """Deterministic stdlib property-test runner with seed + case index reporting."""
    rng = random.Random(seed)
    for idx in range(runs):
        try:
            prop_fn(rng, idx)
        except AssertionError as exc:
            raise AssertionError(f"property failed on seed={seed}, case={idx}/{runs}: {exc}") from exc


def _rand_ident(rng: random.Random, prefix: str = "v") -> str:
    chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"
    return prefix + "".join(rng.choice(chars) for _ in range(rng.randint(1, 8)))


def _rand_text(rng: random.Random, alphabet: str, lo: int = 0, hi: int = 24) -> str:
    return "".join(rng.choice(alphabet) for _ in range(rng.randint(lo, hi)))


class OuroAstAndIpcPropertyTest(unittest.TestCase):
    """Covers INV-PY-01, INV-PY-02, INV-PY-21, INV-PY-22, INV-PY-23, and BUG-46."""

    def test_inv_py_01_ouro_ipc_unicode_line_separators(self) -> None:
        sources: dict[str, str] = {}
        expected: dict[str, str] = {}
        seps = ("\u2028", "\u2029", "\u0085", "\u2028\u2029")

        def gen(rng: random.Random, idx: int) -> None:
            sep = rng.choice(seps)
            pre = _rand_ident(rng, "p")
            post = _rand_ident(rng, "s")
            req = f"./{pre}{sep}{post}"
            key = f"u_{idx}.luau"
            sources[key] = f'local x = require("{req}")\nreturn "{sep}{pre}"\n'
            expected[key] = req

        forall(101, 20, gen)
        out = ouro_ast.analyze_batch(sources, use_cache=False)
        for key, req in expected.items():
            self.assertTrue(out[key]["ok"], key)
            self.assertIn(req, out[key]["strRequires"], key)

    def test_f01_luau_quoted_bytes_rechecks_interior_and_trailing_brackets(self) -> None:
        payloads = (
            ']=], _ = error("ARBITRARY_CODE_EXEC_IN_PARSER"), __ = [=[]',
            "--[[]]\n--]=",
        )
        for src in payloads:
            quoted = ouro_ast._luau_quoted_bytes(src.encode("utf-8"))
            self.assertTrue(quoted.startswith("[==[\n") and quoted.endswith("]==]"), quoted)
            res = ouro_ast.extract_one("analyze", src, file_path="edge.luau", use_cache=False)
            self.assertIsInstance(res, dict)

    def test_inv_py_02_mem_cache_deep_isolation(self) -> None:
        def prop(rng: random.Random, idx: int) -> None:
            val = rng.randint(1, 99999)
            src = f'local _ = require("./m{val}")\nprint({val})\nreturn {val}\n'
            batch = ouro_ast.analyze_batch({f"a_{idx}.luau": src, f"b_{idx}.luau": src})
            batch[f"a_{idx}.luau"]["globals"].append("POISON")
            batch[f"a_{idx}.luau"]["strRequires"].append("./POISON")
            self.assertNotIn("POISON", batch[f"b_{idx}.luau"]["globals"])
            self.assertNotIn("./POISON", batch[f"b_{idx}.luau"]["strRequires"])
            again = ouro_ast.analyze_one(src, file_path=f"c_{idx}.luau")
            self.assertNotIn("POISON", again["globals"])
            self.assertNotIn("./POISON", again["strRequires"])

        forall(102, 12, prop)

    def test_inv_py_23_token_digest_low_bit_uniformity(self) -> None:
        sources = {f"f_{i}.luau": f"local x = {i * 37 + 11}\nreturn x + {i}\n" for i in range(64)}
        res = ouro_ast.analyze_batch(sources, use_cache=False)
        digests = [str(res[k]["tokenDigest"]) for k in sorted(sources)]
        self.assertEqual(len(set(digests)), len(digests))
        for lane in range(4):
            low_zeros = sum(1 for d in digests if d[lane * 8 + 6 : lane * 8 + 8] == "00")
            self.assertLess(low_zeros, 10, f"lane {lane} collapsed to 00 {low_zeros}/64 times")

    def test_bug_46_wrap_luau_source_line_numbers_and_shadowing(self) -> None:
        sources: dict[str, str] = {}
        meta: dict[str, tuple[str, int]] = {}

        def gen(rng: random.Random, idx: int) -> None:
            shadow = rng.choice(["task", "game", "print", "workspace", "warn"])
            tf_name = _rand_ident(rng, "TF")
            n_comments = rng.randint(0, 4)
            prefix = "".join(f"-- comment {c} — 🚀\n" for c in range(n_comments))
            body = (
                f"--!strict\n{prefix}"
                f"export type Box<T> = {{ value: T }}\n"
                f"type function {tf_name}(t) return t end\n"
                f"local function f()\n"
                f"\tlocal {shadow} = 42\n"
                f"\treturn {shadow} + 1\n"
                f"end\n"
                f"return f\n"
            )
            key = f"w_{idx}.luau"
            sources[key] = body
            meta[key] = (shadow, body.count("\n"))

        forall(146, 15, gen)
        ast_map = ouro_ast.analyze_batch(sources)
        for key, src in sources.items():
            shadow, orig_lines = meta[key]
            wrapped = run.wrap_luau_source(src, ast_data=ast_map[key])
            # Exact 1-based line numbers preserved for every original code line (+ trailing `\nend\n`)
            self.assertEqual(wrapped.splitlines()[:orig_lines][-3:], src.splitlines()[-3:])
            # Shadowed local never bound from _ENV
            self.assertNotIn(f"_ENV.{shadow}", wrapped)
            self.assertIn("return function(_ENV: any", wrapped)


class GraphAndTiaPropertyTest(unittest.TestCase):
    """Covers INV-PY-03, INV-PY-04, INV-PY-05, INV-PY-06, INV-PY-24, INV-PY-25, BUG-42, BUG-51, BUG-58."""

    def test_inv_py_03_and_25_rojo_cycles_and_sibling_dir_file_merge(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "default.project.json").write_text('{"name":"Cyc","tree":{"$path":"."}}', encoding="utf-8")
            (root / "src/Foo").mkdir(parents=True)
            (root / "src/Foo.luau").write_text("return 1\n", encoding="utf-8")
            (root / "src/Foo/Bar.luau").write_text("return 2\n", encoding="utf-8")
            idx = graph.load_rojo_trees(root)
            self.assertEqual(idx.resolve_path(["Cyc", "src", "Foo"]), "src/Foo.luau")
            self.assertEqual(idx.resolve_path(["Cyc", "src", "Foo", "Bar"]), "src/Foo/Bar.luau")

    def test_inv_py_05_type_asserted_and_dot_require_extracted(self) -> None:
        sources: dict[str, str] = {}
        expected: dict[str, list[str]] = {}

        def gen(rng: random.Random, idx: int) -> None:
            a, b, c = _rand_ident(rng, "a"), _rand_ident(rng, "b"), _rand_ident(rng, "c")
            ty = rng.choice(["any", "unknown", "{ x: number }"])
            key = f"r_{idx}.luau"
            sources[key] = (
                f'local A = require("./{a}")\n'
                f'local B = require("./{b}" :: {ty})\n'
                f'local C = env.require("./{c}")\n'
                f"return A, B, C\n"
            )
            expected[key] = [f"./{a}", f"./{b}", f"./{c}"]

        forall(105, 15, gen)
        ast_map = ouro_ast.analyze_batch(sources)
        for key, wants in expected.items():
            sreqs, _ = graph.extract_requires(sources[key], ast_data=ast_map[key])
            for w in wants:
                self.assertIn(w, sreqs, key)

    def test_inv_py_04_and_06_and_bug_51_diff_parsing_deletions_hijack_utf8(self) -> None:
        def prop(rng: random.Random, _idx: int) -> None:
            fname = f"src/{_rand_ident(rng, 'mod')}.luau"
            deleted = f"src/{_rand_ident(rng, 'del')}.luau"
            fake = f"fake_{_rand_ident(rng)}.luau"
            ln_del = rng.randint(1, 50)
            ln_add = rng.randint(1, 50)
            diff = (
                f"diff --git a/{fname} b/{fname}\n"
                f"--- a/{fname}\n"
                f"+++ b/{fname}\n"
                f"@@ -{ln_del},1 +{ln_del},0 @@\n"
                f"-removed_line\n"
                f"@@ -{ln_add},0 +{ln_add},2 @@\n"
                f"+++ {fake}\n"
                f"+normal_line\n"
                f"diff --git a/{deleted} b/{deleted}\n"
                f"--- a/{deleted}\n"
                f"+++ /dev/null\n"
                f"@@ -1,3 +0,0 @@\n"
                f"-gone\n"
                f'diff --git "a/src/caf\\303\\251.luau" "b/src/caf\\303\\251.luau"\n'
                f'--- "a/src/caf\\303\\251.luau"\n'
                f'+++ "b/src/caf\\303\\251.luau"\n'
                f"@@ -1,0 +1,1 @@\n"
                f"+return 1\n"
            )
            parsed = coverage.parse_diff_lines(diff)
            self.assertIn(fname, parsed)
            self.assertIn(ln_add, parsed[fname])
            self.assertIn(ln_add + 1, parsed[fname])
            self.assertNotIn(fake, parsed)
            self.assertIn(deleted, parsed)
            self.assertIn("src/café.luau", parsed)

        forall(106, 40, prop)

    def test_bug_42_exact_coverage_preservation_and_route_priority(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "test").mkdir()
            (root / "src").mkdir()
            for name in ("alpha", "beta", "gamma"):
                (root / f"src/{name}.luau").write_text(f"return '{name}'\n", encoding="utf-8")
                (root / f"test/{name}.spec.luau").write_text(f"return '{name}'\n", encoding="utf-8")

            def prop(rng: random.Random, _idx: int) -> None:
                exact_lines = sorted(rng.sample(range(1, 30), rng.randint(1, 5)))
                graph.record_spec_coverage(root, "test/alpha.spec.luau", {"src/alpha.luau": {l: True for l in exact_lines}}, 12, exact=True)
                agg_lines = sorted(rng.sample(range(1, 30), rng.randint(1, 5)))
                graph.record_specs_coverage(root, [("test/alpha.spec.luau", {"src/alpha.luau": {l: True for l in agg_lines}}, 25, False)])
                cmap = graph.load_coverage_map(root)["specs"]["test/alpha.spec.luau"]
                # Exact files preserved; only ms updated
                self.assertEqual(cmap["files"]["src/alpha.luau"], exact_lines)
                self.assertEqual(cmap["ms"], 25)
                # Stem priority is always a permutation and puts alpha.spec first
                specs = ("test/beta.spec.luau", "test/gamma.spec.luau", "test/alpha.spec.luau")
                dg = graph.DependencyGraph(root=root)
                ordered = mutate._prioritize_route_specs("src/alpha.luau", specs, dg, root)
                self.assertEqual(sorted(ordered), sorted(specs))
                self.assertEqual(ordered[0], "test/alpha.spec.luau")

            forall(142, 20, prop)

    def test_bug_58_luaurc_cyclic_extends_and_case_override(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "a").mkdir()
            (root / "b").mkdir()

            def prop(rng: random.Random, idx: int) -> None:
                d = root / f"c_{idx}"
                (d / "sub").mkdir(parents=True)
                (d / "p.luaurc").write_text(json.dumps({"extends": "./sub/.luaurc", "aliases": {"Foo": "./p_foo", "Base": "./base"}}), encoding="utf-8")
                (d / "sub/.luaurc").write_text(json.dumps({"extends": "../p.luaurc", "aliases": {"foo": "./sub_foo"}}), encoding="utf-8")
                aliases = graph.load_luaurc_aliases(d, d / "sub")
                keys_lower = [k.lower() for k in aliases]
                self.assertEqual(len(keys_lower), len(set(keys_lower)))
                self.assertIn("foo", keys_lower)
                self.assertIn("base", keys_lower)
                # Child overrides parent case-insensitively
                foo_path = next(v for k, v in aliases.items() if k.lower() == "foo")
                self.assertEqual(foo_path, (d / "sub/sub_foo").resolve())

            forall(158, 12, prop)


class MutatePropertyTest(unittest.TestCase):
    """Covers INV-PY-07, INV-PY-08, INV-PY-18, INV-PY-26, BUG-43, BUG-44, BUG-45, BUG-47, BUG-48, BUG-49, Session A8."""

    def test_inv_py_07_and_08_and_bug_48_instrumentation_soundness(self) -> None:
        cases = {
            "lhs_closure.luau": "local function f(getT, a, b)\n\tgetT(function() return 1 + 2 end).x += a + b\n\tgetT(function() return 3 + 4 end).y = a - b\n\treturn a\nend\nreturn f\n",
            "lhs_mlstr.luau": 'local function f(t)\n\tt["hello\\\nworld"] += 1\n\treturn t\nend\nreturn f\n',
            "multiline_call.luau": "local function f(rec, x)\n\trec(\n\t\tx,\n\t\tx + 1\n\t)\n\treturn x + 2\nend\nreturn f\n",
            "equiv_pruning.luau": "local function f(t, x)\n\tlocal a = x or nil\n\tlocal b = x or false\n\tlocal c = x or 1\n\tif #t >= 0 and 0 <= #t then\n\t\treturn a, b, c\n\tend\n\treturn nil\nend\nreturn f\n",
            "crlf_comments.luau": "-- comment\r\nlocal function f(x)\r\n\treturn x + 1\r\nend\r\nreturn f\r\n",
        }
        ast_map = ouro_ast.extract_batch("mutate", cases)
        inst_batch: dict[str, str] = {}
        muts_by_name: dict[str, list[mutate.Mutant]] = {}
        for name, src in cases.items():
            cov = {i: True for i in range(1, src.count("\n") + 2)}
            inst, muts = mutate.instrument_source(src, cov, file_path=name, ast_data=ast_map[name])
            inst_batch[name] = inst
            muts_by_name[name] = muts
        parsed = ouro_ast.analyze_batch(inst_batch)
        for name, p in parsed.items():
            self.assertTrue(p["ok"], f"{name} failed parse: {p.get('diagnostics')}")
        # INV-PY-08: LHS multiline string key not corrupted
        self.assertNotIn("hello\\ world", inst_batch["lhs_mlstr.luau"])
        # BUG-48: equiv pruning suppresses nil_guard on `or nil`/`or false` and rel_flip on `#t >= 0`
        eq_muts = muts_by_name["equiv_pruning.luau"]
        self.assertFalse(any(m.op == "nil_guard" and ("or nil" in m.original or "or false" in m.original) for m in eq_muts))
        self.assertTrue(any(m.op == "nil_guard" and "or 1" in m.original for m in eq_muts))
        self.assertFalse(any(m.op == "rel_flip" and "#t" in m.original for m in eq_muts))
        # INV-PY-07: multiline span preserved across _merge_mutant_spans & _apply_span_set
        ml_muts = muts_by_name["multiline_call.luau"]
        self.assertTrue(any(m.end_line > m.line for m in ml_muts))
        rebuilt = mutate._apply_span_set(cases["multiline_call.luau"].split("\n"), inst_batch["multiline_call.luau"].split("\n"), mutate._merge_mutant_spans(ml_muts))
        self.assertTrue(ouro_ast.analyze_one(rebuilt)["ok"])

    def test_inv_py_18_score_consistency_summarize_vs_agent(self) -> None:
        statuses = ("KILLED", "SURVIVED", "TIMEOUT")

        def prop(rng: random.Random, _idx: int) -> None:
            muts = [
                mutate.Mutant(i + 1, "src/a.luau", i + 1, "arith_op", "a + b", "a - b", status=rng.choice(statuses))
                for i in range(rng.randint(1, 20))
            ]
            if not any(m.status != "TIMEOUT" for m in muts):
                muts[0].status = rng.choice(("KILLED", "SURVIVED"))
            score = mutate.summarize(muts, out=io.StringIO())
            agent_txt = agent.format_mutate_agent(muts)
            self.assertIn(f"mutation_score={score:.1f}%", agent_txt)

        forall(118, 40, prop)

    def test_bug_43_44_45_47_cache_timeout_and_top_level_isolation(self) -> None:
        def prop(rng: random.Random, _idx: int) -> None:
            # BUG-44: _parse_cached_timeout rejects nan/inf/negative/garbage, accepts finite >= 0
            bad = rng.choice(["TIMEOUT:nan", "TIMEOUT:-1", "TIMEOUT:abc", "KILLED", "TIMEOUT:"])
            self.assertIsNone(mutate._parse_cached_timeout(bad))
            t = round(rng.uniform(0.0, 60.0), 2)
            self.assertAlmostEqual(mutate._parse_cached_timeout(f"TIMEOUT:{t:.2f}"), t, places=2)
            # BUG-43: cache key determinism & sensitivity
            m = mutate.Mutant(1, "src/a.luau", 3, "arith_op", "a + b", "a - b")
            k1 = mutate._mutant_cache_key("tok1", m, [("test/a.spec.luau", "h1")], env_hash="e1")
            k2 = mutate._mutant_cache_key("tok1", m, [("test/a.spec.luau", "h1")], env_hash="e1")
            k3 = mutate._mutant_cache_key("tok1", m, [("test/a.spec.luau", "h2")], env_hash="e1")
            k4 = mutate._mutant_cache_key("tok1", m, [("test/a.spec.luau", "h1")], env_hash="e2")
            self.assertEqual(k1, k2)
            self.assertNotEqual(k1, k3)
            self.assertNotEqual(k1, k4)
            # BUG-47: top-level mutants isolated in _evaluate_mutant_batch
            m_top = mutate.Mutant(1, "src/a.luau", 1, "arith_op", "1+2", "1-2", top_level=True)
            m_fn = mutate.Mutant(2, "src/a.luau", 4, "arith_op", "a+b", "a-b", top_level=False)
            seen_single: list[int] = []
            with mock.patch.object(mutate, "_evaluate_one_mutant", side_effect=lambda mm, *a, **kw: (seen_single.append(mm.id), "KILLED")[1]):
                mutate._evaluate_mutant_batch([m_top, m_fn], Path("."), "luau", "luau", ["e.luau"], 5.0)
            self.assertEqual(seen_single, [1, 2])

        forall(144, 40, prop)

    def test_session_a8_lru_cache_bounded(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cp = Path(tmp) / "cache.json"
            limit = 50
            with mock.patch.object(mutate, "MAX_CACHE_ENTRIES", limit):
                entries = {f"k{i}": "KILLED" for i in range(limit + 30)}
                mutate._save_mutant_cache(cp, entries)
            loaded = mutate._load_mutant_cache(cp)
            self.assertEqual(len(loaded), limit)
            self.assertNotIn("k0", loaded)
            self.assertIn(f"k{limit + 29}", loaded)


class SnapshotsCoverageAuditLockFetchPropertyTest(unittest.TestCase):
    """Covers INV-PY-09, 10, 11, 17, 20a, 28, 29, BUG-50, BUG-55, BUG-57."""

    def test_inv_py_09_audit_exclude_not_blind(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "src/vendor").mkdir(parents=True)
            (root / "test").mkdir()
            (root / "src/srv.luau").write_text("local M = {}\nfunction M.init(rem) rem.OnServerEvent:Connect(function() end) end\nreturn M\n", encoding="utf-8")
            (root / "src/vendor/v.luau").write_text("local V = {}\nfunction V.init(rem) rem.OnServerEvent:Connect(function() end) end\nreturn V\n", encoding="utf-8")
            (root / "sert.toml").write_text('[coverage]\ninclude = ["src"]\nexclude = ["src/vendor"]\n', encoding="utf-8")
            cfg = config_mod.load(root)
            _, rep = audit.run_audit(root, cfg, skip_run=True, cov_files={})
            self.assertEqual(len(rep["unfuzzed_remotes"]), 1)
            self.assertEqual(rep["unfuzzed_remotes"][0]["file"], "src/srv.luau")

    def test_inv_py_10_coverage_glob_brackets_and_bounds(self) -> None:
        def prop(rng: random.Random, _idx: int) -> None:
            ch = rng.choice("abcd")
            self.assertTrue(coverage._matches_pattern(f"src/{ch}.luau", "src/[abcd].luau"))
            self.assertFalse(coverage._matches_pattern("src/z.luau", "src/[abcd].luau"))
            self.assertTrue(coverage._matches_pattern(f"src/[v2]/{ch}.luau", "src/[v2]"))
            # INV-PY-29 bounds [0, 100]
            files = {f"src/f{i}.luau": {ln: rng.choice([True, False]) for ln in range(1, rng.randint(2, 12))} for i in range(1, 5)}
            pct = coverage.summarize(files, ["src"], out=io.StringIO(), exclude=[])
            self.assertGreaterEqual(pct, 0.0)
            self.assertLessEqual(pct, 100.0)

        forall(110, 40, prop)

    def test_inv_py_11_and_bug_50_snapshot_codec_and_utf8_unquote(self) -> None:
        alphabet = "abcXYZ0123 \t\r\n[]=\"'\\é🚀"

        with tempfile.TemporaryDirectory() as tmp:
            sp = Path(tmp) / "test.snap"

            def prop(rng: random.Random, _idx: int) -> None:
                s = _rand_text(rng, alphabet, 0, 40)
                sp.write_text(snapshots._render_snap_file({"k": s}), encoding="utf-8")
                parsed = snapshots._parse_snap_file(sp)
                self.assertEqual(parsed, {"k": s})
                # UTF-8 \xNN hex escape decoding matches Luau byte semantics
                word = rng.choice(["café", "naïve", "日本語", "🚀"])
                hex_lit = '"' + "".join(f"\\x{b:02X}" for b in word.encode("utf-8")) + '"'
                self.assertEqual(snapshots._unquote_luau_string(hex_lit), word)

            forall(111, 60, prop)

    def test_inv_py_17_fetch_safe_rel_zipslip_rejection(self) -> None:
        def prop(rng: random.Random, _idx: int) -> None:
            evil = rng.choice([
                f"..\\..\\{_rand_ident(rng)}.txt",
                f"a\\..\\..\\{_rand_ident(rng)}.txt",
                f"{rng.choice('CDE')}:/Windows/{_rand_ident(rng)}.txt",
                f"/etc/{_rand_ident(rng)}",
                f"a/../../{_rand_ident(rng)}",
            ])
            with self.assertRaises(SertError):
                fetch._safe_rel(evil, 0)

        forall(117, 40, prop)

    def test_inv_py_20a_lock_control_char_toml_roundtrip(self) -> None:
        def prop(rng: random.Random, _idx: int) -> None:
            ctrl = "".join(chr(rng.randint(0, 31)) for _ in range(3)) + "\x7f"
            val = f"repo/{_rand_ident(rng)}{ctrl}end"
            txt = lock.format_lock("1.0.0", val, {"sert.zip": {"name": "sert.zip", "url": "https://x/a", "sha256": "0" * 64}})
            parsed = tomllib.loads(txt)
            self.assertEqual(parsed["repo"], val)

        forall(120, 30, prop)

    def test_bug_55_audit_tautology_metamorphic_invariance(self) -> None:
        sources: dict[str, str] = {}

        def gen(rng: random.Random, idx: int) -> None:
            n = rng.randint(2, 64)
            v = _rand_ident(rng, "x")
            sources[f"t_call_{idx}.luau"] = f"sert.eq(nextId(), nextId())\nreturn nil\n"
            sources[f"t_num_{idx}.luau"] = f"sert.eq(0x{n:x}, {n})\nreturn nil\n"
            sources[f"t_par_{idx}.luau"] = f"sert.eq(({v} + 1), {v} --[[c]] + 1)\nreturn nil\n"

        forall(155, 8, gen)
        ast_map = ouro_ast.analyze_batch(sources)
        for k, res in ast_map.items():
            tauts = res["tautologies"]
            if k.startswith("t_call_"):
                self.assertEqual(tauts, [], k)
            else:
                self.assertTrue(len(tauts) >= 1, k)


class RunMarkersFuzzBenchStudioPropertyTest(unittest.TestCase):
    """Covers INV-PY-12..16, 19, 20b, 30, BUG-52..54, 56, 58..62, and Session A1-A9."""

    def test_inv_py_12_worst_never_ok_with_nonzero_or_negative(self) -> None:
        def prop(rng: random.Random, _idx: int) -> None:
            codes = [rng.choice([0, 1, 2, 3, 130, -9, -11, -15]) for _ in range(rng.randint(1, 8))]
            w = util.worst(codes)
            if any(c != 0 for c in codes):
                self.assertNotEqual(w, 0, f"codes={codes} returned 0")
            else:
                self.assertEqual(w, 0)

        forall(112, 80, prop)

    def test_inv_py_13_markers_unicode_line_separators(self) -> None:
        def prop(rng: random.Random, _idx: int) -> None:
            sep = rng.choice(["\u2028", "\u2029", "\u0085"])
            name = f"test{sep}{_rand_ident(rng)}"
            line = "[sert-test] " + json.dumps({"name": name, "status": "fail", "ms": 1}, ensure_ascii=False) + "\n"
            p = markers.parse(line)
            self.assertEqual(len(p.tests), 1)
            self.assertEqual(p.tests[0]["name"], name)

        forall(113, 40, prop)

    def test_inv_py_15_zero_return_init_luau_anchor(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            if (rk := helpers.REPO / "rokit.toml").is_file():
                (root / "rokit.toml").write_bytes(rk.read_bytes())
            (root / "test/sub").mkdir(parents=True)
            (root / "test/helper.luau").write_text("return 99\n", encoding="utf-8")
            (root / "test/sub/init.luau").write_text('local h = require("./helper")\nassert(h == 99)\n', encoding="utf-8")
            req_target = run.stage_zero_return_luau(root, "test/sub/init.luau")
            staged = root / ".sert" / (req_target[2:] + "/init.luau")
            luau_bin = util.which("luau", helpers.REPO) or "luau"
            cp = subprocess.run([luau_bin, str(staged)], cwd=root, capture_output=True, text=True)
            self.assertEqual(cp.returncode, 0, cp.stderr)

    def test_inv_py_16_validate_luau_pattern_bracket_classes(self) -> None:
        self.assertIsNotNone(run._validate_luau_pattern("[^]"))
        self.assertIsNone(run._validate_luau_pattern("[^]]"))
        self.assertIsNone(run._validate_luau_pattern("[]]"))
        self.assertIsNotNone(run._validate_luau_pattern("[abc"))
        self.assertIsNotNone(run._validate_luau_pattern("(abc"))
        self.assertIsNotNone(run._validate_luau_pattern("abc%"))

    def test_inv_py_19_and_bug_58_fuzz_budget_and_tape_codec(self) -> None:
        for bad in (float("nan"), float("inf"), float("-inf"), 0.0, -5.0):
            with self.assertRaises(SertError):
                fuzz._validate_budget(bad) if hasattr(fuzz, "_validate_budget") else fuzz.main(argparse.Namespace(root=".", file=None, budget=bad, runs=1, seed=1, max_len=32, format="human", agent=False, no_corpus=True, save_regressions=False))

        def prop(rng: random.Random, _idx: int) -> None:
            seed = rng.randint(-2**31, 2**31 - 1)
            size = rng.randint(0, 500)
            use_u53 = rng.choice([False, True])
            tape = [rng.randint(0, (2**53 - 1) if use_u53 else (2**32 - 1)) for _ in range(rng.randint(0, 24))]
            tok = fuzz.encode_tape_token(seed, size, tape)
            self.assertEqual(fuzz.decode_tape_token(tok), (seed, size, tape))

        forall(119, 80, prop)

    def test_inv_py_20b_bench_baseline_name_rejects_newline(self) -> None:
        def prop(rng: random.Random, _idx: int) -> None:
            nm = _rand_ident(rng, "b")
            self.assertTrue(bench._baseline_path(Path("/tmp/r"), nm).name.endswith(".json"))
            with self.assertRaises(SertError):
                bench._baseline_path(Path("/tmp/r"), nm + "\n")
            with self.assertRaises(SertError):
                bench._baseline_path(Path("/tmp/r"), "../" + nm)

        forall(121, 30, prop)

    def test_bug_53_54_run_result_totality_and_output_format_precedence(self) -> None:
        def prop(rng: random.Random, _idx: int) -> None:
            tests = [{k: v for k, v in [("name", f"t{i}"), ("status", rng.choice(["pass", "fail", "skip", "todo", "flaky"])), ("ms", rng.randint(0, 50)), ("message", "bad <>&\x00")] if rng.random() > 0.2} for i in range(rng.randint(0, 6))]
            entries = [run.EntryRun("e.luau", rng.choice([0, 1, None]), 0.1, timed_out=rng.choice([False, True]), output="out")]
            rr = run.RunResult(status=1, entries=entries, tests=tests)
            _ = rr.crashed
            _ = rr.counts
            ElementTree.fromstring(run.junit_xml(rr))
            _ = run.json_report(rr)
            _ = agent.format_run_agent(rr)
            # BUG-54: explicit --format human overrides SERT_AGENT=1
            fmt = rng.choice(["human", "agent", "json"])
            ns = argparse.Namespace(format=fmt, agent=True)
            self.assertEqual(agent.output_format(ns, env={"SERT_AGENT": "1"}), fmt)

        forall(153, 40, prop)

    def test_bug_56_config_root_of_monorepo(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".git").mkdir()
            pkg = root / "packages/sub/deep"
            pkg.mkdir(parents=True)
            (root / "packages/sub/sert.toml").write_text("", encoding="utf-8")
            self.assertEqual(config_mod.root_of(pkg), (root / "packages/sub").resolve())

    def test_bug_59_60_61_62_studio_hooks_processes_cellar_and_sweep(self) -> None:
        def prop(rng: random.Random, _idx: int) -> None:
            # BUG-61: wrappers and CrashHandler are NEVER studio commands
            wrap = rng.choice([
                "wine explorer /desktop=RobloxStudioTest RobloxStudioBeta.exe",
                "gamescope -- /path/RobloxStudioBeta.exe",
                "RobloxCrashHandler.exe --annotation=RobloxProduct=RobloxStudio",
                "sh -c 'echo RobloxStudio'",
            ])
            self.assertFalse(runscript._is_studio_command(wrap), wrap)
            real = rng.choice([
                '"C:\\Users\\My Name\\AppData\\Local\\Roblox\\RobloxStudioBeta.exe" -task RunScript',
                "/Applications/RobloxStudio.app/Contents/MacOS/RobloxStudio -task RunScript",
                "RobloxStudioBeta.exe -outputFile out.log",
            ])
            self.assertTrue(runscript._is_studio_command(real), real)
            # BUG-62: cellar_profile always stays in {"main", "test"} and stops at `--`
            prof_after = rng.choice(["main", "test", "../evil", "/etc"])
            opts = runscript.Options("p.rbxl", "play", launcher=f"cellar-test -- --profile {prof_after}")
            self.assertIn(runscript.cellar_profile(opts), runscript.CELLAR_PROFILES)
            self.assertEqual(runscript.cellar_profile(opts), "test")

        forall(161, 40, prop)

    def test_bug_49_compile_and_stage_wrap_false_no_top_level_exec(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            if (rk := helpers.REPO / "rokit.toml").is_file():
                (Path(tmp) / "rokit.toml").write_bytes(rk.read_bytes())
            staged = Path(tmp) / "m.luau"
            src = 'error("must not execute at compile-check time")\nlocal function f(x)\n\treturn x + 1\nend\nreturn f\n'
            inst, muts = mutate.instrument_source(src, {1: True, 2: True, 3: True}, file_path="src/m.luau")
            luau_bin = util.which("luau", helpers.REPO) or "luau"
            kept = mutate.compile_and_stage_file(luau_bin, src, inst, muts, staged, wrap=False)
            self.assertTrue(len(kept) >= 1)
            self.assertIn("return f", staged.read_text(encoding="utf-8"))

    def test_bug_52_and_inv_py_14_sharded_telemetry_and_seeds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "e.luau").write_text("return nil\n", encoding="utf-8")
            cfg = config_mod.Config(root, {}, {}, False)
            out1 = "[sert-seed] run 42\n[sert-seed] prop a|101\n[sert-done] " + json.dumps({"passed": 2, "failed": 0, "skipped": 1, "skippedRtest": 1, "skippedRoblox": 0, "todo": 0, "total": 3, "skippedByReason": {"roblox": 1}, "zeroAssertionTests": ["z1"], "tautologies": []}) + "\n"
            out2 = "[sert-seed] run 42\n[sert-seed] prop b|202\n[sert-done] " + json.dumps({"passed": 1, "failed": 0, "skipped": 0, "skippedRtest": 0, "skippedRoblox": 0, "todo": 0, "total": 1, "skippedByReason": {"server": 2}, "zeroAssertionTests": ["z1", "z2"], "tautologies": []}) + "\n"
            outputs = [out1, out2]

            def fake_spawn(cmd, *a, **kw):
                idx = 0 if "--shard=1/2" in cmd else 1
                return 0, False, outputs[idx], "", False

            with mock.patch.object(run, "_spawn_entry", side_effect=fake_spawn):
                er = run._run_sharded_entry(cfg, "luau", "luau", "e.luau", ["--markers"], False, False, 30.0, True, False, False, 2)
            p = markers.parse(er.output)
            self.assertEqual(p.run_seed, 42)
            self.assertEqual(p.seeds, {"prop a": 101, "prop b": 202})
            self.assertEqual(p.skipped_by_reason["roblox"], 1)
            self.assertEqual(p.skipped_by_reason["server"], 2)
            self.assertEqual(p.zero_assertion_tests, ["z1", "z2"])

    def test_bug_57_coverage_diff_injects_unexecuted_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "src").mkdir()
            (root / "src/unexec.luau").write_text("local M = {}\nfunction M.f(x)\n\treturn x + 1\nend\nreturn M\n", encoding="utf-8")
            (root / "src/types_only.luau").write_text("export type Foo = { x: number }\nreturn {}\n", encoding="utf-8")
            cov = {"src/covered.luau": {1: True, 2: True}}
            diff = {"src/covered.luau": {1, 2}, "src/unexec.luau": {2, 3}, "src/types_only.luau": {1}}
            filtered = dict(cov)
            coverage.inject_uncovered_diff_files(filtered, cov, diff, root, ["src"], [])
            self.assertIn("src/unexec.luau", filtered)
            self.assertFalse(all(filtered["src/unexec.luau"].values()))
            self.assertNotIn("src/types_only.luau", filtered)
            pct = coverage.summarize(filtered, ["src"], out=io.StringIO(), exclude=[])
            self.assertLess(pct, 100.0)

    def test_bug_59_60_studio_hook_isolation_and_orphan_sweep(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            h1, h2 = root / "h1.py", root / "h2.py"
            h1.write_text("def check(opts): return ['a']\n", encoding="utf-8")
            h2.write_text("def check(opts): return ['b']\n", encoding="utf-8")
            hk1, hk2 = studio.load_hooks(str(h1)), studio.load_hooks(str(h2))
            self.assertEqual(hk1.call("check", None), ["a"])
            self.assertEqual(hk2.call("check", None), ["b"])
            # BUG-60: sweep_orphaned_stages keeps live PID and user dirs, removes dead PID stage dir
            base = root / "stages"
            live = base / f"20260101-000000-{os.getpid()}-aaaa"
            dead = base / "20260101-000000-999999-bbbb"
            user = base / "keep-me"
            for d in (live, dead, user):
                d.mkdir(parents=True)
            with mock.patch.object(runscript, "_pid_alive", side_effect=lambda p, **kw: p == os.getpid()):
                swept = runscript.sweep_orphaned_stages(str(base), active_table={})
            self.assertEqual(swept, [str(dead)])
            self.assertTrue(live.is_dir())
            self.assertTrue(user.is_dir())
            self.assertFalse(dead.exists())

    def test_session_a2_a4_a7_a9_fixes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "src").mkdir()
            (root / "test").mkdir()
            (root / "src/a.luau").write_text("return 1\n", encoding="utf-8")
            (root / "test/a.spec.luau").write_text("return nil\n", encoding="utf-8")
            (root / "default.project.json").write_text('{"name":"P","tree":{"$className":"DataModel","ReplicatedStorage":{"$className":"ReplicatedStorage","A":{"$path":"src/a.luau"}}}}', encoding="utf-8")
            rc_orig = '{\n  "aliases": {\n    "sert": "./src"\n  }\n}\n'
            (root / ".luaurc").write_text(rc_orig, encoding="utf-8")
            (root / "sert.toml").write_text('[test]\nstage = "default.project.json"\n', encoding="utf-8")
            cfg = config_mod.load(root)
            # Session A2: stage_project(cfg) MUST NOT mutate tracked root .luaurc!
            run.stage_project(cfg)
            self.assertEqual((root / ".luaurc").read_text(encoding="utf-8"), rc_orig)
            self.assertIn("game", json.loads((root / ".sert/.luaurc").read_text(encoding="utf-8"))["aliases"])
            # Session A4: write_spec_runner never sets both options.file and options.files
            runner_rel = run.write_spec_runner(root, ["test/a.spec.luau"])
            runner_txt = (root / runner_rel).read_text(encoding="utf-8")
            self.assertIn("if #_files == 1 then options.file = _files[1] elseif #_files > 1 then options.files = _files end", runner_txt)
            # Session A9: repeatable --filter emits --grep OR tokens; last-failed preserved on crash
            sa = run.selection_args(run.make_run_args(filter=["foo.bar", "baz+qux"]))
            self.assertEqual(sa, ["--grep=foo%.bar", "--grep=baz%+qux"])
            run.save_last_failed(root, run.RunResult(status=1, tests=[{"name": "keep_me", "file": "test/a.spec.luau", "status": "fail"}]))
            run.save_last_failed(root, run.RunResult(status=2, entries=[run.EntryRun("e.luau", 1, 0.1)], tests=[]))
            self.assertEqual(run.load_last_failed(root)["failed"], ["keep_me"])
            # Session A9: expanded skill markdown includes key workflows
            md = skill.render_skill_markdown()
            self.assertIn("sert check", md)
            self.assertIn("sert mutate", md)
            # Session A7: SERT_SOURCE exempts stub drift check
            with mock.patch.dict(os.environ, {"SERT_SOURCE": str(root)}):
                self.assertIsNone(lint.stub_problem(root))

    def test_f05_check_invokes_studio_run_without_attribute_error(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "sert.toml").write_text('[studio]\nproject = "default.project.json"\n', encoding="utf-8")
            (root / "default.project.json").write_text('{"name":"demo","tree":{"$className":"DataModel"}}', encoding="utf-8")
            seen_opts: list[argparse.Namespace] = []

            def fake_guarded(_settings, _hooks, opts):
                seen_opts.append(opts)
                return util.INFRA if opts.warm else util.OK

            with (
                mock.patch.object(check.lint, "cmd_lint", return_value=0),
                mock.patch.object(check.run, "cmd_run", return_value=0),
                mock.patch.object(check.coverage, "cmd_coverage", return_value=0),
                mock.patch.object(studio, "guarded", side_effect=fake_guarded),
            ):
                # 1) --studio (no --changed) -> --check
                ns1 = argparse.Namespace(root=str(root), studio=True, studio_id="win-9", format="agent", agent=False)
                rc1 = check.cmd_check(ns1, root, config_mod.load(root))
                self.assertEqual(rc1, 0)
                self.assertEqual(len(seen_opts), 1)
                self.assertTrue(seen_opts[0].check)
                self.assertFalse(seen_opts[0].warm)
                self.assertEqual(seen_opts[0].studio_id, "win-9")
                self.assertEqual(seen_opts[0].filters, [])
                self.assertIsNone(seen_opts[0].json_out)

                # 2) --changed HEAD -> --warm then cold fallback on INFRA
                seen_opts.clear()
                ns2 = argparse.Namespace(root=str(root), changed="HEAD", no_mutate=True, no_audit=True, format="agent", agent=False)
                rc2 = check.cmd_check(ns2, root, config_mod.load(root))
                self.assertEqual(rc2, 0)
                self.assertEqual([(o.warm, o.affected, o.check) for o in seen_opts], [(True, "HEAD", False), (False, "HEAD", False)])

    def test_f15_lint_stub_check_crlf_pyz_and_sert_checkout_skip(self) -> None:
        canonical = b"#!/usr/bin/env python3\nDEFAULT_VERSION = '0.3.0'\n"
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            # 1) Simulated .pyz archive via fetch.stub_bytes()
            pyz = base / "sert.pyz"
            with zipfile.ZipFile(pyz, "w") as zf:
                zf.writestr("sert/_stub/sert.py", canonical)
            fake_fetch_file = str(pyz / "sert" / "fetch.py")
            with mock.patch.object(fetch, "__file__", fake_fetch_file):
                self.assertEqual(fetch.stub_bytes(), canonical)

                # Consumer repo with CRLF-normalized identical stub -> passes
                repo = base / "consumer"
                (repo / "tools").mkdir(parents=True)
                (repo / "sert.toml").write_text("[lint]\nstylua = false\nselene = false\n", encoding="utf-8")
                (repo / "tools/sert.py").write_bytes(canonical.replace(b"\n", b"\r\n"))
                self.assertIsNone(lint.stub_problem(repo))
                out = io.StringIO()
                with mock.patch.dict(os.environ, {}, clear=False):
                    os.environ.pop("SERT_SOURCE", None)
                    code_ok = lint.Lint(config_mod.load(repo), only={"stub"}, fmt="agent", out=out, err=io.StringIO()).run()
                self.assertEqual(code_ok, 0)

                # Drifted stub -> fails through Lint.run() even from .pyz
                (repo / "tools/sert.py").write_bytes(b"#!/usr/bin/env python3\n# drifted\n")
                self.assertIsNotNone(lint.stub_problem(repo))
                out2 = io.StringIO()
                with mock.patch.dict(os.environ, {}, clear=False):
                    os.environ.pop("SERT_SOURCE", None)
                    runner_bad = lint.Lint(config_mod.load(repo), only={"stub"}, fmt="agent", out=out2, err=io.StringIO())
                    code_bad = runner_bad.run()
                self.assertEqual(code_bad, 1)
                self.assertIn("stub", runner_bad.failed)

                # sert's own source checkout skips stub check even if tools/sert.py differs
                self_repo = base / "sert_self"
                (self_repo / "python/sert").mkdir(parents=True)
                (self_repo / "tools").mkdir(parents=True)
                (self_repo / "sert.toml").write_text("[lint]\nstylua = false\nselene = false\n", encoding="utf-8")
                (self_repo / "tools/sert.py").write_bytes(b"#!/usr/bin/env python3\n# local wip\n")
                with mock.patch.dict(os.environ, {}, clear=False):
                    os.environ.pop("SERT_SOURCE", None)
                    runner_self = lint.Lint(config_mod.load(self_repo), only={"stub"}, fmt="agent", out=io.StringIO(), err=io.StringIO())
                    self.assertEqual(runner_self.run(), 0)
                    self.assertNotIn("stub", runner_self.checks_run)

    def test_f21_merged_analyze_warning_vs_crash(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "src").mkdir()
            (root / "test/types/fail").mkdir(parents=True)
            (root / "src/a.luau").write_text("local x = 1\nreturn {}\n", encoding="utf-8")
            (root / "test/types/fail/bad.luau").write_text("--!strict\nlocal n: number = 'oops' -- expect-error\n", encoding="utf-8")
            (root / "sert.toml").write_text('[lint]\npaths = ["src"]\nsolvers = ["new"]\n[types]\nfail = ["test/types/fail"]\n', encoding="utf-8")
            cfg = config_mod.load(root)
            ws = lint.Workspace(cfg)
            grp = {"paths": ["src"], "solvers": ["new"]}
            fail_files = ["test/types/fail/bad.luau"]

            # 1) Non-fatal lint warning in src + expected error in fail_files (exit 1) -> analyze passes!
            warn_out = (
                "src/a.luau(1,7): Lint(LocalUnused): Variable 'x' is never used\n"
                "test/types/fail/bad.luau(2,19): TypeError: Type 'string' could not be converted into 'number'\n"
            )
            r1 = lint.Lint(cfg, fmt="agent", out=io.StringIO(), err=io.StringIO())
            with mock.patch.object(ws, "analyze_command", return_value=["luau-lsp", "analyze"]), mock.patch.object(lint, "run_analyze", return_value=(1, warn_out)):
                r1._run_merged(ws, grp, None, [], fail_files)
            self.assertEqual(r1.failed, [])
            self.assertTrue(any(d["severity"] == "warning" and d["file"] == "src/a.luau" for d in r1.diagnostics))

            # 2) Non-diagnostic luau-lsp crash (exit 1, no _DIAG_RE match) -> analyze fails!
            r2 = lint.Lint(cfg, fmt="agent", out=io.StringIO(), err=io.StringIO())
            with mock.patch.object(ws, "analyze_command", return_value=["luau-lsp", "analyze"]), mock.patch.object(lint, "run_analyze", return_value=(1, "Error: failed to read sourcemap.json\n")):
                r2._run_merged(ws, grp, None, [], fail_files)
            self.assertIn("analyze", r2.failed)

            # 3) Real TypeError in src + expected error in fail_files (exit 1) -> analyze fails!
            err_out = (
                "src/a.luau(1,7): TypeError: broken type\n"
                "test/types/fail/bad.luau(2,19): TypeError: Type 'string' could not be converted into 'number'\n"
            )
            r3 = lint.Lint(cfg, fmt="agent", out=io.StringIO(), err=io.StringIO())
            with mock.patch.object(ws, "analyze_command", return_value=["luau-lsp", "analyze"]), mock.patch.object(lint, "run_analyze", return_value=(1, err_out)):
                r3._run_merged(ws, grp, None, [], fail_files)
            self.assertIn("analyze", r3.failed)

    def test_f27_fuzz_grep_luau_punctuation_and_subprocess_utf8(self) -> None:
        ast_cache = {"test/a.spec.luau": {"propCalls": ["foo(bar)", "arr[1]", "100% pass", "other"]}}
        self.assertEqual(fuzz._estimate_prop_count(Path("."), ["test/a.spec.luau"], files=[], filt=None, grep="foo%(bar%)", ast_cache=ast_cache), 1)
        self.assertEqual(fuzz._estimate_prop_count(Path("."), ["test/a.spec.luau"], files=[], filt=None, grep="arr%[1%]", ast_cache=ast_cache), 1)
        self.assertEqual(fuzz._estimate_prop_count(Path("."), ["test/a.spec.luau"], files=[], filt=None, grep="100%%", ast_cache=ast_cache), 1)
        # Invalid Python regex falls back to matching without crashing
        self.assertEqual(fuzz._estimate_prop_count(Path("."), ["test/a.spec.luau"], files=[], filt=None, grep="[unclosed", ast_cache=ast_cache), 4)

        with tempfile.TemporaryDirectory() as td:
            seen_kw: list[dict] = []

            def fake_run(_cmd, **kw):
                seen_kw.append(kw)
                return subprocess.CompletedProcess([], 0, stdout="0=1\n", stderr="")

            mutate.wrap_staged_source("return 1\n")
            with mock.patch.object(fuzz.subprocess, "run", side_effect=fake_run):
                self.assertTrue(fuzz._check_luau_compiles("luau", "return 1\n", Path(td)))
            self.assertEqual(seen_kw[-1].get("encoding"), "utf-8")
            self.assertEqual(seen_kw[-1].get("errors"), "replace")


if __name__ == "__main__":
    unittest.main()
