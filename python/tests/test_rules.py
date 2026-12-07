"""Tests for `[lint.rules]`, `[[lint.rule]]`, and `[[lint.rojo_drift]]` powered by Ouro AST."""

from __future__ import annotations

import argparse
import io
import json
import pathlib
import tempfile

from helpers import Case
from sert import config as config_mod, lint, rules


class RulesAndRojoDriftTest(Case):
    def test_builtin_ast_rules_strict_annotate_prefer_const_and_legacy_globals(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "src").mkdir()
            (root / "sert.toml").write_text(
                '[lint]\npaths = ["src"]\nstylua = false\nselene = false\nstub = false\n\n'
                "[lint.rules]\n"
                "strict_header = true\n"
                "annotate_functions = true\n"
                "prefer_const = true\n"
                "legacy_globals = true\n",
                encoding="utf-8",
            )
            (root / "src/Good.luau").write_text(
                "--!strict\n"
                "const M = {}\n"
                "local counter = 0\n"
                "function M.inc(step: number): number\n"
                "\tcounter += step\n"
                "\ttask.wait(0.1)\n"
                "\treturn counter\n"
                "end\n"
                "return M\n",
                encoding="utf-8",
            )
            (root / "src/Bad.luau").write_text(
                "--!nonstrict\n"
                "local immutable = 1\n"
                "local function foo(x)\n"
                "\twait(1)\n"
                "\treturn x + immutable + tick()\n"
                "end\n"
                "return foo\n",
                encoding="utf-8",
            )
            cfg = config_mod.load(root)
            self.assertTrue(rules.is_configured(cfg))
            diags = rules.run_rules(cfg)
            bad_codes = {(d["file"], d["code"]) for d in diags}
            self.assertNotIn("src/Good.luau", {d["file"] for d in diags})
            self.assertIn(("src/Bad.luau", "strict_header"), bad_codes)
            self.assertIn(("src/Bad.luau", "annotate_functions"), bad_codes)
            self.assertIn(("src/Bad.luau", "prefer_const"), bad_codes)
            self.assertIn(("src/Bad.luau", "legacy_globals"), bad_codes)

            # Verify integration with `sert lint --only rules --format json`
            out, err = io.StringIO(), io.StringIO()
            code = lint.cmd_lint_streams(
                argparse.Namespace(root=str(root), files=[], changed=None, dry_run=False, fix=False, skip=[], only=["rules"], format="json", agent=False),
                root=root,
                cfg=cfg,
                skip_fetch=True,
                out=out,
                err=err,
            )
            self.assertEqual(code, 1)
            payload = json.loads(out.getvalue())
            self.assertIn("rules", payload["summary"]["failed_checks"])

    def test_custom_rules_modes_confinement_patterns_file_and_rojo_drift(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "src/Shared").mkdir(parents=True)
            (root / "tools").mkdir()
            (root / "tools/deprecated.txt").write_text("# comment\nOldProp\n", encoding="utf-8")
            (root / "default.project.json").write_text(
                json.dumps({
                    "name": "Game",
                    "globIgnorePaths": ["**/*.spec.luau"],
                    "tree": {
                        "$className": "DataModel",
                        "Lighting": {"$className": "Lighting", "$properties": {"Brightness": 2}},
                        "ReplicatedStorage": {"$className": "ReplicatedStorage", "Shared": {"$path": "src/Shared"}},
                    },
                }),
                encoding="utf-8",
            )
            (root / "test.project.json").write_text(
                json.dumps({
                    "name": "GameTest",
                    "globIgnorePaths": ["**/*.spec.luau"],
                    "tree": {
                        "$className": "DataModel",
                        "Lighting": {"$className": "Lighting", "$properties": {"Brightness": 1}},
                        "ReplicatedStorage": {"$className": "ReplicatedStorage", "Shared": {"$path": "src/Shared"}},
                    },
                }),
                encoding="utf-8",
            )
            (root / "sert.toml").write_text(
                '[lint]\npaths = ["src"]\n\n'
                '[[lint.rule]]\nname = "no-math-random"\npattern = "\\\\bmath\\\\.random\\\\b"\nmode = "code"\n\n'
                '[[lint.rule]]\nname = "asset-confinement"\npattern = "rbxassetid://\\\\d+"\nmode = "code_and_strings"\nallow_in = ["src/Shared/Config.luau"]\n\n'
                '[[lint.rule]]\nname = "deprecated-api"\npatterns_file = "tools/deprecated.txt"\nmode = "code"\n\n'
                '[[lint.rojo_drift]]\nname = "game-vs-test"\nbase = "default.project.json"\ntarget = "test.project.json"\n',
                encoding="utf-8",
            )
            (root / "src/Shared/Config.luau").write_text(
                '--!strict\n-- math.random in comment is ignored\nconst note = "math.random in string is ignored"\nconst ID = "rbxassetid://12345"\nreturn { note = note, ID = ID }\n',
                encoding="utf-8",
            )
            (root / "src/Shared/Bad.luau").write_text(
                '--!strict\nconst r = math.random()\nconst badId = "rbxassetid://999"\nconst x = { OldProp = 1 }\nreturn { r = r, badId = badId, x = x }\n',
                encoding="utf-8",
            )
            cfg = config_mod.load(root)
            diags = rules.run_rules(cfg)
            hits = {(d["file"], d["code"]) for d in diags}
            self.assertNotIn("src/Shared/Config.luau", {d["file"] for d in diags})
            self.assertIn(("src/Shared/Bad.luau", "no-math-random"), hits)
            self.assertIn(("src/Shared/Bad.luau", "asset-confinement"), hits)
            self.assertIn(("src/Shared/Bad.luau", "deprecated-api"), hits)
            self.assertIn(("test.project.json", "rojo_drift"), hits)

    def test_rules_edge_cases_dot_dirs_doublestar_syntax_errors_and_dir_scope(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "sert").mkdir()
            (root / "src").mkdir()
            (root / "test/types/fail").mkdir(parents=True)
            (root / "sert.toml").write_text(
                '[lint]\npaths = ["src", "sert"]\nstylua = false\nselene = false\nstub = false\n\n'
                '[types]\nfail = ["test/types/fail"]\n\n'
                "[lint.rules]\nstrict_header = true\nprefer_const = true\nlegacy_globals = true\n"
                'exclude = ["src/SkipBuiltin.luau"]\n\n'
                '[[lint.rule]]\nname = "no-rand"\npattern = "\\\\bmath\\\\.random\\\\b"\nmode = "code"\n',
                encoding="utf-8",
            )
            # Real user directory named `sert/` must NOT be dropped by `.sert/**` ignore.
            (root / "sert/Real.luau").write_text("wait(1)\n", encoding="utf-8")
            # Leading `--!native` before `--!strict` is valid; `(f())` must NOT be flagged for prefer_const.
            (root / "src/NativeStrict.luau").write_text(
                "--!native\n--!strict\nconst function f(): (number, number) return 1, 2 end\nlocal a, b = (f())\nreturn a, b\n",
                encoding="utf-8",
            )
            # Excluded from builtins, but still subject to custom [[lint.rule]].
            (root / "src/SkipBuiltin.luau").write_text("local x = math.random()\nreturn x\n", encoding="utf-8")
            # Syntax error must emit parse_error (not false strict_header / code-mode comment hit).
            (root / "src/Broken.luau").write_text("--!strict\n-- math.random()\nlocal x = \n", encoding="utf-8")
            # Negative type probe under [types].fail must be excluded by default_ignores.
            (root / "test/types/fail/BadType.luau").write_text("wait(1)\n", encoding="utf-8")

            cfg = config_mod.load(root)
            diags = rules.run_rules(cfg, default_ignores=lint.default_ignores(cfg))
            hits = {(d["file"], d["code"]) for d in diags}
            self.assertIn(("sert/Real.luau", "strict_header"), hits)
            self.assertIn(("sert/Real.luau", "legacy_globals"), hits)
            self.assertNotIn("src/NativeStrict.luau", {d["file"] for d in diags})
            self.assertIn(("src/SkipBuiltin.luau", "no-rand"), hits)
            self.assertNotIn(("src/SkipBuiltin.luau", "strict_header"), hits)
            self.assertIn(("src/Broken.luau", "parse_error"), hits)
            self.assertNotIn(("src/Broken.luau", "no-rand"), hits)
            self.assertNotIn("test/types/fail/BadType.luau", {d["file"] for d in diags})

            # Passing a directory as scope_files must expand its .luau files.
            scoped = rules.run_rules(cfg, scope_files=["sert"], default_ignores=lint.default_ignores(cfg))
            self.assertIn(("sert/Real.luau", "legacy_globals"), {(d["file"], d["code"]) for d in scoped})
