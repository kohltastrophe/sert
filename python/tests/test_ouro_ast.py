"""Unit tests for `sert.ouro_ast`: batched Ouro parser worker, cache, UTF-8/CRLF byte offsets, and AST-enabled mutations/fuzzing."""

from __future__ import annotations

import io
import os
from pathlib import Path
import shutil
import subprocess
import unittest
from unittest import mock

from helpers import Case, have
from sert import audit, coverage, fuzz, graph, mutate, ouro_ast, run, snapshots


def _compile_luau(tmp: Path, name: str, source: str) -> subprocess.CompletedProcess[str]:
    luau_bin = shutil.which("luau") or str(Path.home() / ".rokit/bin/luau")
    p = tmp / name
    p.write_text(source, encoding="utf-8")
    return subprocess.run([luau_bin, str(p)], capture_output=True, text=True, timeout=15.0)


@unittest.skipUnless(have("luau"), "luau CLI required")
class OuroAstTest(Case):
    def test_batch_extraction_and_disk_cache_hits(self) -> None:
        sources = {
            "src/a.luau": "local function a(x: number): number\n\treturn x + 1\nend\nreturn a\n",
            "src/b.luau": "local function b(x: number): boolean\n\treturn x < 10\nend\nreturn b\n",
            "src/dup.luau": "local function a(x: number): number\n\treturn x + 1\nend\nreturn a\n",
        }
        cache_root = self.tmp / "cache"
        with mock.patch.dict(os.environ, {"SERT_CACHE_DIR": str(cache_root)}):
            calls = 0
            orig_run = ouro_ast._run_worker_batch

            def spy_run(*args, **kwargs):
                nonlocal calls
                calls += 1
                return orig_run(*args, **kwargs)

            with mock.patch.object(ouro_ast, "_run_worker_batch", side_effect=spy_run):
                first = ouro_ast.extract_batch("mutate", sources)
                self.assertEqual(calls, 1)
                self.assertTrue(first["src/a.luau"]["ok"])
                self.assertTrue(first["src/b.luau"]["ok"])
                self.assertEqual(first["src/a.luau"]["sites"], first["src/dup.luau"]["sites"])

                second = ouro_ast.extract_batch("mutate", sources)
                self.assertEqual(calls, 1, "second call should be 100% cache hit")
                self.assertEqual(second["src/b.luau"]["sites"], first["src/b.luau"]["sites"])

    def test_syntax_error_skipped_gracefully_with_diagnostics(self) -> None:
        broken = "local function broken(x: number\n\treturn x + 1\nend\n"
        err_buf = io.StringIO()
        with mock.patch("sys.stderr", err_buf):
            inst_m, muts = mutate.instrument_source(broken, {1, 2, 3}, file_path="src/Broken.luau")
        self.assertEqual(inst_m, broken)
        self.assertEqual(muts, [])
        self.assertIn("src/Broken.luau:", err_buf.getvalue())

        err_buf2 = io.StringIO()
        with mock.patch("sys.stderr", err_buf2):
            inst_f, meta = fuzz.instrument_fuzz_source(broken, file_path="src/Broken.luau")
        self.assertEqual(inst_f, broken)
        self.assertEqual((meta["edges"], meta["cmps"]), (0, 0))
        self.assertIn("src/Broken.luau:", err_buf2.getvalue())

    def test_utf8_crlf_and_long_bracket_escaping_preserve_byte_offsets(self) -> None:
        # Non-ASCII UTF-8 bytes (em-dash + emoji), leading newline, CRLF endings, and long brackets `]]` / `]=]`
        src = (
            "\r\n"
            "-- header — 🚀 ]=] ]==]\r\n"
            "local function check(x: number): number\r\n"
            '\tlocal tag = "—]]]=]"\r\n'
            "\tif x < 5 then\r\n"
            "\t\treturn x + 2\r\n"
            "\tend\r\n"
            "\treturn #tag\r\n"
            "end\r\n"
            "return check\r\n"
        )
        inst_m, muts = mutate.instrument_source(src, set(range(1, 12)), file_path="src/Utf8.luau")
        self.assertEqual(len(inst_m.split("\n")), len(src.split("\n")))
        self.assertTrue(any(m.op == "rel_flip" and "x > 5" in m.mutated for m in muts))
        self.assertTrue(any(m.op == "arith_op" and "x - 2" in m.mutated for m in muts))
        cp_m = _compile_luau(self.tmp, "utf8_mut.luau", mutate._direct_source(inst_m))
        self.assertEqual(cp_m.returncode, 0, cp_m.stderr)

        inst_f, meta = fuzz.instrument_fuzz_source(src, file_path="src/Utf8.luau")
        self.assertEqual(len(inst_f.split("\n")), len(src.split("\n")))
        self.assertEqual(meta["edges"], 1)
        self.assertEqual(meta["cmps"], 1)
        self.assertIn("—]]]=]", meta["strings"])
        cp_f = _compile_luau(self.tmp, "utf8_fuzz.luau", inst_f)
        self.assertEqual(cp_f.returncode, 0, cp_f.stderr)

    def test_multiline_semicolon_comments_and_explicit_type_instantiation(self) -> None:
        src = "\n".join(
            [
                "--!strict",
                "local function id<T>(v: T): T return v end",
                "local function compute(a: number, b: number): number",
                "\tlocal x = a -- inline comment",
                "\t\t+ b",
                "\ta = a + 1; b = b - 1",
                "\tif a > 0 -- first check",
                "\t\tand b < 10",
                "\tthen",
                "\t\tlocal g = id<<number>>(a < b and 1 or 2)",
                "\t\treturn g + a",
                "\tend",
                "\treturn a",
                "end",
                "return compute",
            ]
        )
        inst, muts = mutate.instrument_source(src, set(range(1, 16)), file_path="src/Multi.luau")
        # Exact 1:1 line count preservation even with multi-line statements + inline comments!
        self.assertEqual(len(inst.splitlines()), len(src.splitlines()))
        # Multi-line `local x = a + b` mutated cleanly
        self.assertTrue(any(m.line == 4 and m.op == "arith_op" for m in muts), muts)
        # Semicolon-separated statements on line 6 both mutated
        line6_arith = [m for m in muts if m.line == 6 and m.op == "arith_op"]
        self.assertEqual(len(line6_arith), 2, line6_arith)
        # Multi-line `if` condition on line 7 mutated
        self.assertTrue(any(m.line == 7 and m.op == "logic_op" for m in muts), muts)
        # Explicit type instantiation `id<<number>>(...)` never produces bogus `<`/`>` flips, while inner `a < b` does
        line10_rels = [m for m in muts if m.line == 10 and m.op == "rel_flip"]
        self.assertEqual(len(line10_rels), 1, line10_rels)
        self.assertIn("a > b", line10_rels[0].mutated)
        # Compiles cleanly with zero peel/bisect needed
        cp = _compile_luau(self.tmp, "multi.luau", mutate._direct_source(inst))
        self.assertEqual(cp.returncode, 0, cp.stderr)

    def test_fuzz_nested_comparisons_and_negative_numbers_runtime_semantics(self) -> None:
        src = (
            "local function judge(a: number, b: number, c: number): boolean\n"
            "\tif (a == 1234) ~= (b < -42) then\n"
            "\t\tlocal d = c - 999\n"
            "\t\tif (a <= b) == (d >= -3.5) then\n"
            '\t\t\treturn true\n'
            "\t\tend\n"
            "\tend\n"
            "\treturn false\n"
            "end\n"
            "assert(judge(1234, 2000, 1000) == true)\n"
            "assert(judge(1234, 0, 1000) == false)\n"
            "assert(judge(-200, -100, 1000) == true)\n"
            "assert(judge(1234, -100, 1000) == false)\n"
        )
        cp_orig = _compile_luau(self.tmp, "nested_orig.luau", src)
        self.assertEqual(cp_orig.returncode, 0, cp_orig.stderr)
        inst, meta = fuzz.instrument_fuzz_source(src, file_path="src/Nested.luau")
        self.assertEqual(len(inst.splitlines()), len(src.splitlines()))
        self.assertEqual(meta["edges"], 2)
        self.assertEqual(meta["cmps"], 10)  # 6 in judge() + 4 in assert(... == ...)
        self.assertIn(1234, meta["numbers"])
        self.assertIn(-42, meta["numbers"])
        self.assertIn(999, meta["numbers"])
        self.assertNotIn(-999, meta["numbers"], "binary subtraction `c - 999` must stay positive 999")
        self.assertIn(-3.5, meta["numbers"])
        cp = _compile_luau(self.tmp, "nested_fuzz.luau", inst)
        self.assertEqual(cp.returncode, 0, cp.stderr)

    def test_analyze_cross_runtime_parity_luau_lute_lune(self) -> None:
        src = (
            "--!strict\n"
            'local RS = game:GetService("ReplicatedStorage")\n'
            'local M = require(RS:WaitForChild("Shared").Foo)\n'
            'local Util = require("./util")\n'
            "type Box<T> = { value: T }\n"
            "function M.run(x: number): number\n"
            "\tsert.eq((x + 1), x --[[c]] + 1)\n"
            "\treturn x\n"
            "end\n"
            "return M\n"
        )
        baseline = ouro_ast.analyze_one(src, use_cache=False)
        self.assertTrue(baseline["ok"])

        # Compare against lute and lune when available on the machine.
        candidates: list[tuple[str, str]] = []
        if lute_bin := shutil.which("lute"):
            candidates.append(("lute", lute_bin))
        lune_storage = sorted((Path.home() / ".rokit/tool-storage/lune-org/lune").glob("*/lune"))
        if lune_storage:
            candidates.append(("lune", str(lune_storage[-1])))

        for runner_name, bin_path in candidates:
            other = ouro_ast.analyze_one(src, luau_bin=bin_path, runner=runner_name, use_cache=False)
            self.assertEqual(other, baseline, f"{runner_name} output diverged from luau")

    def test_analyze_in_memory_and_disk_cache_and_token_digest(self) -> None:
        src1 = "-- header comment\nlocal function f(x: number)\n\treturn x + 1\nend\nreturn f\n"
        src2 = "local function f( x : number ) -- trailing\nreturn x+1 end return f"
        src3 = "local function f(x: number)\n\treturn x + 2\nend\nreturn f\n"
        cache_root = self.tmp / "cache2"
        ouro_ast.clear_memory_cache()
        with mock.patch.dict(os.environ, {"SERT_CACHE": str(cache_root)}):
            calls = 0
            orig_run = ouro_ast._run_worker_batch

            def spy_run(*args, **kwargs):
                nonlocal calls
                calls += 1
                return orig_run(*args, **kwargs)

            with mock.patch.object(ouro_ast, "_run_worker_batch", side_effect=spy_run):
                a1 = ouro_ast.analyze_one(src1)
                self.assertEqual(calls, 1)
                # Second call hits in-memory cache (0 worker calls, 0 disk reads)
                with mock.patch.object(ouro_ast, "_cache_path", side_effect=AssertionError("should hit mem cache")):
                    a1_mem = ouro_ast.analyze_one(src1)
                self.assertEqual(a1_mem["tokenDigest"], a1["tokenDigest"])
                self.assertEqual(calls, 1)

                # Clear memory cache -> hits disk cache (still 0 extra worker calls)
                ouro_ast.clear_memory_cache()
                a1_disk = ouro_ast.analyze_one(src1)
                self.assertEqual(a1_disk["tokenDigest"], a1["tokenDigest"])
                self.assertEqual(calls, 1)

        self.assertEqual(mutate._normalized_tokens_digest(src1), mutate._normalized_tokens_digest(src2))
        self.assertNotEqual(mutate._normalized_tokens_digest(src1), mutate._normalized_tokens_digest(src3))

    def test_analyze_error_recovery_and_snapshot_skip_write(self) -> None:
        broken_spec = (
            'local Foo = require("./foo")\n'
            'sert.inlineSnapshot(1, "old")\n'
            "local function bad(x:\n"
            "\treturn Foo\n"
        )
        data = ouro_ast.analyze_one(broken_spec)
        self.assertFalse(data["ok"])
        self.assertTrue(data["diagnostics"])
        # Error-recovered AST still surfaces top-level require
        self.assertIn("./foo", data["strRequires"])

        # Inline snapshot updater must refuse to write syntax-broken files
        spec_path = self.tmp / "test/broken.spec.luau"
        spec_path.parent.mkdir(parents=True, exist_ok=True)
        spec_path.write_text(broken_spec, encoding="utf-8")
        err_buf = io.StringIO()
        with mock.patch("sys.stderr", err_buf):
            records = snapshots.apply_inline_updates(
                self.tmp,
                [{"kind": "inline", "file": "test/broken.spec.luau", "line": 2, "ordinal": 1, "actual": "new"}],
            )
        self.assertEqual(records, [])
        self.assertEqual(spec_path.read_text(encoding="utf-8"), broken_spec)
        self.assertIn("skipping inline update", err_buf.getvalue())

    def test_analyze_graph_audit_coverage_and_run_accuracy(self) -> None:
        # 1. Graph: block-scoped local/const chains + multiline + pcall(require, ...)
        graph_src = (
            'const RS: ReplicatedStorage = game\n\t:GetService("ReplicatedStorage")\n'
            'local Shared = RS:WaitForChild("Shared")\n'
            "local function inner()\n"
            "\tlocal Shared = 123\n"
            "\treturn Shared\n"
            "end\n"
            "local A = require(Shared.Alpha)\n"
            "local ok, B = pcall(require, Shared.Beta)\n"
            'local C = require("./local_mod")\n'
            "return { A, B, C, inner }\n"
        )
        str_reqs, chain_reqs = graph.extract_requires(graph_src)
        self.assertEqual(str_reqs, ["./local_mod"])
        self.assertEqual(
            chain_reqs,
            [
                ("game", ["ReplicatedStorage", "Shared", "Alpha"]),
                ("game", ["ReplicatedStorage", "Shared", "Beta"]),
            ],
        )

        # 2. Coverage: pure types / type functions / delimiter lines excluded
        cov_src = (
            "--!strict\n"
            "export type Foo = {\n"
            "\ta: number,\n"
            "\tb: string,\n"
            "}\n"
            "type function Id(t)\n"
            "\treturn t\n"
            "end\n"
            "local x: number = 1\n"
            "if x > 0 then\n"
            "\tx += 1\n"
            "end\n"
            "return x\n"
        )
        self.assertEqual(coverage._executable_lines(cov_src), {9, 10, 11, 13})

        # 3. Run: lexical AstExprGlobal excludes shadowed locals & type functions, preserves UTF-8 lines
        run_src = (
            "--!strict\n"
            "-- comment — 🚀\n"
            "type function Vector3(t)\n"
            "\treturn t\n"
            "end\n"
            "local task = { wait = function() end }\n"
            "local function go()\n"
            "\ttask.wait()\n"
            "\treturn game:GetService('Players')\n"
            "end\n"
            "return go\n"
        )
        wrapped = run.wrap_luau_source(run_src)
        self.assertIn("local game = _ENV.game;", wrapped)
        self.assertNotIn("_ENV.task", wrapped)
        self.assertNotIn("_ENV.Vector3", wrapped)
        # Original lines stay on their exact 1-based line numbers
        w_lines = wrapped.splitlines()
        self.assertIn("game:GetService('Players')", w_lines[8])
        self.assertEqual(w_lines[10], "return go")

        # 4. Audit: paren/comment-normalized tautologies + const exports
        spec_p = self.tmp / "test/ast_audit.spec.luau"
        spec_p.parent.mkdir(parents=True, exist_ok=True)
        spec_p.write_text(
            "local x = 1\n"
            "sert.eq((x + 1), x --[[note]] + 1)\n"
            "sert.eq(0x10, 16)\n"
            "sert.doesNotThrow(function<T>(a: T): () end)\n",
            encoding="utf-8",
        )
        tauts = audit.scan_spec_tautologies([spec_p], self.tmp)
        self.assertEqual([t["kind"] for t in tauts], ["tautology-eq", "tautology-eq", "tautology-does-not-throw"])

        mod_src = (
            "const M = {}\n"
            "function M.pub()\n"
            "\tlocal function nested() return 1 end\n"
            "\treturn nested()\n"
            "end\n"
            "return table.freeze(M)\n"
        )
        exports = audit._extract_module_exports(mod_src, "src/Mod.luau")
        self.assertEqual([(e.name, e.start_line, e.end_line) for e in exports], [("M.pub", 2, 5)])


if __name__ == "__main__":
    unittest.main()
