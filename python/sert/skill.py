"""Dynamic CLI skill schema & AI-agent SKILL.md renderer for `sert init --skill/--stdout/--json`."""

from __future__ import annotations

import argparse
from pathlib import Path
from typing import Any

from . import VERSION, agent
from .util import write_atomic

SKILL_REL = ".agents/skills/sert/SKILL.md"

_SKILL_MD = """\
---
name: sert
description: Luau & Roblox testing, linting, coverage, mutation testing, auditing, fuzzing, benchmarking, and Studio/Cloud execution with sert.
---

# sert — Agent Verification Guide

Use `sert` for every Luau/Roblox verification loop. Prefer `--agent` (or `SERT_AGENT=1`) for compact token-efficient output, and `--format json` for machine-readable envelopes.

## Primary Workflows
- Fast closed-loop check on your diff: `sert check --changed --agent`
- Strict anti-reward-hacking check: `sert check --audit --agent`
- Run tests: `sert run --agent` (use `--affected`, `--failed`, `--filter <pat>`, `--timeout <sec>`)
- Audit test quality: `sert audit --agent` (flags zero-assertion tests, tautologies, vacuous properties, unfuzzed remotes, uncovered exports)
- Property & corpus fuzzing: `sert fuzz --agent` (persists crashing seeds under `.sert/corpus/`)
- Mutation testing: `sert mutate --diff HEAD --agent`
- Benchmarks: `sert bench --agent`
- Snapshots: `sert.inlineSnapshot(val, expected)` / `sert.snapshot(val)` — update with `sert run -u` (never in CI)
- Lint & type probes: `sert lint --agent` (scope with `sert lint FILE...` or `--changed`, format with `--fix`)

## Luau Testing Primitives
- Target gating: `sert.env` (`roblox`, `server`, `client`, `luau`) — tag specs accurately; headless `luau` skips engine targets while Studio runs them.
- Deterministic simulation & VOPR: `sert.sim.vopr` for seeded actor/fault simulation, plus `linearizable` concurrency checks.
- Performance & allocation guards: `sert.noAllocs` to assert zero heap allocations in hot loops.
- Roblox UI & engine conformance: `sert.roblox.Layout` for GuiObject overlap/bounds checks and `conformance` suites for double-vs-Studio parity.

## Operational Guardrails (Read Before Running)
- **Timeout spin-loop guard**: Always keep a finite `--timeout` (default 300s; use e.g. `--timeout 30` on fast unit loops). Never disable timeouts on untrusted loops.
- **Monorepos & sub-packages**: Pass `--root <pkg>` (or set `SERT_ROOT`) to target a nested `sert.toml` without `cd`.
- **Studio target tags & `allTargets`**: Specs tagged `roblox`/`server`/`client` are skipped in pure Luau and executed via `sert studio` (prefer `--warm` if Studio is open; cold Studio launches are serialized). When filtering Studio suites, check `allTargets` so client/server tags are not silently dropped.
- **Studio auth (`Quick Sign-In`)**: If `sert studio` exits `2` with an authentication / Quick Sign-In prompt, STOP immediately and report the block to the user — do not retry in a loop.
- **Local `sert` overrides**: Set `SERT_SOURCE=/path/to/sert` or `[override] sert = "..."` in `sert.local.toml` when testing against a local sert checkout (`sert lint` automatically exempts the stub check under overrides).
"""

_COMMAND_SUMMARIES: dict[str, str] = {
    "run": "Run Luau specs and test entries with markers, sharding, coverage, and snapshots.",
    "lint": "Run StyLua, Selene, luau-lsp analyze (old/new solvers), type probes, declarative rules/drift, and stub checks.",
    "check": "Closed-loop verification pipeline (lint, tests, coverage, audit, mutate, studio).",
    "coverage": "Summarize LCOV coverage, diff coverage, missed line ranges, and shields.io badges.",
    "mutate": "AST-driven incremental mutation testing over covered Luau source lines.",
    "audit": "Detect zero-assertion tests, tautologies, vacuous properties, unfuzzed remotes, and uncovered exports.",
    "fuzz": "Coverage-guided property fuzzing with persistent crash corpus and replay.",
    "bench": "Run Luau microbenchmarks with baseline saving and regression thresholds.",
    "studio": "Execute Roblox specs inside warm or cold Roblox Studio (Edit / Play / Server / Client).",
    "cloud": "Run Roblox specs remotely via Roblox Open Cloud Luau Execution.",
    "fetch": "Download and verify pinned Luau runtime/type assets from sert.lock.",
    "lock": "Write or update sert.lock checksums for pinned sert assets.",
    "init": "Scaffold sert.toml / tools/sert.py or export AI-agent SKILL.md and CLI schema.",
}


def _extract_flags(parser: argparse.ArgumentParser) -> list[str]:
    flags: list[str] = []
    for action in parser._actions:
        if not action.option_strings or action.dest == "help":
            continue
        opts = "/".join(action.option_strings)
        meta = ""
        if action.nargs != 0 and not isinstance(action, (argparse._StoreTrueAction, argparse._StoreFalseAction, argparse._CountAction)):
            m = action.metavar if isinstance(action.metavar, str) else action.dest.upper()
            meta = f" {m}"
        flags.append(f"{opts}{meta}")
    return flags


def skill_schema() -> dict[str, Any]:
    """Dynamically introspect `cli.COMMANDS` and each subcommand's argparse parser."""
    from . import cli

    commands: dict[str, Any] = {}
    for name, (_mod, help_text) in cli.COMMANDS.items():
        if name == "ghost":
            continue
        try:
            parser = cli.build([name])
            sub = next(a for a in parser._actions if isinstance(a, argparse._SubParsersAction)).choices[name]
            flags = _extract_flags(sub)
        except Exception:
            flags = []
        commands[name] = {
            "summary": _COMMAND_SUMMARIES.get(name, help_text or ""),
            "flags": flags,
        }
    return {
        "schema_version": agent.SCHEMA_VERSION,
        "sert_version": VERSION,
        "exit_codes": {"0": "ok", "1": "failed", "2": "infra_or_usage", "3": "timeout", "130": "interrupted"},
        "commands": commands,
    }


def render_skill_markdown() -> str:
    return _SKILL_MD


def install_skill(target: Path, *, force: bool = False) -> Path:
    dest = Path(target)
    if dest.is_dir() or dest.suffix.lower() != ".md":
        dest = dest / "SKILL.md"
    if not dest.exists() or force:
        dest.parent.mkdir(parents=True, exist_ok=True)
        write_atomic(dest, render_skill_markdown().encode("utf-8"))
    return dest
