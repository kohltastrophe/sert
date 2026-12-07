"""Load and validate `sert.toml` (plus `sert.local.toml`), and locate project roots."""

from __future__ import annotations

from dataclasses import dataclass
import difflib
import os
from pathlib import Path
import subprocess
import tomllib
from typing import Any

from .util import SertError

CONFIG, LOCAL = "sert.toml", "sert.local.toml"
_S, _B, _N, _L, _SL = "str", "bool", "num", "list", "str|list"

SCHEMA: dict[str, Any] = {
    "sert": {"version": _S, "repo": _S},
    "test": {"entries": _L, "specs": _SL, "runner": _S, "stage": (_S, _B), "globals": (_S, _B), "codegen": _B, "jobs": _N, "timeout": _N, "entry_timeout": _N, "repeat": _N, "slowest": _N, "allow_focused": _B, "args": _L, "files": _SL, "setup": _S},
    "lint": {"paths": _L, "project": (_S, _B), "solvers": _L, "definitions": _L, "ignore": _L, "stylua": _B, "selene": _B, "selene_paths": _L, "stub": _B, "extra": _L, "analyze": "table_list", "rules": "table", "rule": "table_list", "rojo_drift": "table_list"},
    "lint.analyze": {"name": _S, "paths": _L, "ignore": _L, "solvers": _L, "platform": _S, "defs": _B, "definitions": _L, "sourcemap": _B},
    "lint.rules": {"strict_header": _B, "annotate_functions": _B, "prefer_const": _B, "legacy_globals": _B, "paths": _L, "exclude": _L},
    "lint.rule": {"name": _S, "pattern": _S, "message": _S, "mode": _S, "paths": _L, "exclude": _L, "allow_in": _L, "exempt_line": _S, "patterns_file": _S, "member_access": _B},
    "lint.rojo_drift": {"base": _S, "target": _S, "name": _S, "ignore_keys": _L},
    "types": {"pass": _SL, "fail": _SL, "solvers": _L, "definitions": _L, "sourcemap": _B, "ignore": _L, "defs": _B},
    "coverage": {"include": _L, "exclude": _L, "min": _N, "file": _S, "badge": (_S, _B)},
    "mutate": {"include": _L, "exclude": _L, "min": _N, "jobs": _N, "timeout": _N, "max_mutants": _N, "codegen": _B, "operators": _L, "cache": (_S, _B), "specs": "any_table", "benign_calls": _L, "cosmetic_properties": _L, "cosmetic_props": _L},
    "studio": {"project": _S, "place": _S, "specs": _SL, "runner": _S, "config": _S, "out": _S, "sides": _L, "mode": _SL, "device": _S, "studio_device": _S, "clients": _N, "warm": _B, "timeout": _N, "bridge": _S, "hooks": _S, "launcher": _S, "list_command": _L, "run_level": _S, "studio": _S, "capture": _B, "suite": _S, "suites": "named_tables", "drift": "table_list", "tags": _L, "exclude_tags": _L, "sequential": _B, "sweep": _B, "all_targets": _B, "client_timeout": _N, "fail_on_script_errors": _B, "ready_attribute": _S, "ready_timeout": _N},
    "studio.suite": {"default": _B, "mode": _SL, "sides": _L, "device": _S, "studio_device": _S, "clients": _N, "specs": _SL, "project": _S, "place": _S, "runner": _S, "config": _S, "out": _S, "timeout": _N, "hooks": _S, "launcher": _S, "list_command": _L, "run_level": _S, "warm": _B, "studio": _S, "bridge": _S, "capture": _B, "drift": "table_list", "tags": _L, "exclude_tags": _L, "args": _L, "sequential": _B, "sweep": _B, "all_targets": _B, "client_timeout": _N, "fail_on_script_errors": _B, "ready_attribute": _S, "ready_timeout": _N},
    "studio.drift": {"dir": _S, "path": _S, "name": _S, "project": _S, "tree": _L, "ignore": _L, "specs": _SL},
    "cloud": {"universe": (_S, _N), "place": (_S, _N), "api_key_env": _S, "script": _S, "specs": _SL, "project": _S, "place_file": _S, "shard_limit": _N, "max_workers": _N, "jobs": _N, "timeout": _N, "poll_interval": _N, "runner": _S, "config": _S, "shards": _L, "sides": _L, "out": _S},
    "fuzz": {"budget": _N, "runs": _N, "seeds": _N, "corpus": _S, "specs": _SL, "include": _L, "exclude": _L, "jobs": _N, "codegen": _B, "save_regressions": _B},
    "audit": {"strict": _B, "allow_unfuzzed_remotes": _B, "include": _L, "exclude": _L, "paths": _L},
    "bench": {"baseline": _S, "threshold": _N, "specs": _SL, "fail_pct": _N},
    "override": "any_table",
    "release": "any_table",
}


def merge(base: dict[str, Any], extra: dict[str, Any]) -> dict[str, Any]:
    return {**base, **{k: (merge(base[k], v) if isinstance(v, dict) and isinstance(base.get(k), dict) else v) for k, v in extra.items()}}


def _describe_value(val: Any) -> str:
    if isinstance(val, bool):
        return "true" if val else "false"
    if isinstance(val, str):
        return f'the string "{val}"'
    if isinstance(val, (int, float)):
        return f"the number {val}"
    return "an array" if isinstance(val, list) else ("a table" if isinstance(val, dict) else type(val).__name__)


def _type_ok(spec: Any, val: Any) -> tuple[bool, str]:
    checks = {
        _S: (isinstance(val, str), "a string"),
        _B: (isinstance(val, bool), "true or false"),
        _N: (isinstance(val, (int, float)) and not isinstance(val, bool), "a number"),
        _L: (isinstance(val, list), "an array"),
        _SL: (isinstance(val, (str, list)), "an array or a string"),
    }
    if isinstance(spec, str) and spec in checks:
        return checks[spec]
    if isinstance(spec, tuple):
        parts = [_type_ok(s, val) for s in spec]
        return any(ok for ok, _ in parts), " or ".join(desc for _, desc in parts)
    return True, ""


def _suggest(name: str, valid: Any) -> str:
    hit = difflib.get_close_matches(name, sorted(valid), n=1, cutoff=0.6)
    return f" (did you mean `{hit[0]}`?)" if hit else ""


def _validate_table(table: dict[str, Any], schema_key: str, prefix: str, problems: list[str]) -> None:
    spec = SCHEMA.get(schema_key)
    if not isinstance(spec, dict):
        return
    for key, val in table.items():
        if key not in spec:
            problems.append(f"unknown key {prefix}.{key}{_suggest(key, spec)}")
            continue
        expected = spec[key]
        if expected == "any_table":
            if not isinstance(val, dict):
                problems.append(f"{prefix}.{key} must be a table, not {_describe_value(val)}")
        elif expected == "table":
            if not isinstance(val, dict):
                problems.append(f"{prefix}.{key} must be a table, not {_describe_value(val)}")
            else:
                _validate_table(val, f"{schema_key}.{key}", f"[{schema_key}.{key}]", problems)
        elif expected == "named_tables":
            if not isinstance(val, dict):
                problems.append(f"{prefix}.{key} must be a table, not {_describe_value(val)}")
            else:
                sub = f"{schema_key}.{key[:-1]}" if key.endswith("s") else f"{schema_key}.{key}"
                for sname, sval in val.items():
                    _validate_table(sval, sub, f"[{schema_key}.{key}.{sname}]", problems) if isinstance(sval, dict) else problems.append(f"[{schema_key}.{key}.{sname}] must be a table, not {_describe_value(sval)}")
        elif expected == "table_list":
            if not isinstance(val, list):
                problems.append(f"{prefix}.{key} must be an array, not {_describe_value(val)}")
            else:
                sub = f"{schema_key}.{key}"
                for idx, item in enumerate(val, 1):
                    _validate_table(item, sub, f"[{sub} #{idx}]", problems) if isinstance(item, dict) else problems.append(f"[{sub} #{idx}] must be a table, not {_describe_value(item)}")
        else:
            ok, want = _type_ok(expected, val)
            if not ok:
                problems.append(f"{prefix}.{key} must be {want}, not {_describe_value(val)}")


def problems_in(data: dict[str, Any]) -> list[str]:
    problems, top_tables = [], [k for k in SCHEMA if "." not in k]
    for key, val in data.items():
        if key not in top_tables:
            problems.append(f"unknown table [{key}]{_suggest(key, top_tables)}")
        elif not isinstance(val, dict):
            problems.append(f"[{key}] must be a table, not {_describe_value(val)}")
        else:
            _validate_table(val, key, f"[{key}]", problems)
    return problems


def _read_toml(path: Path, label: str) -> dict[str, Any]:
    try:
        data = tomllib.loads(path.read_text(encoding="utf-8-sig"))
    except (OSError, UnicodeDecodeError, tomllib.TOMLDecodeError) as err:
        raise SertError(f"{label}: {err}") from err
    if probs := problems_in(data):
        raise SertError("\n".join(f"{label}: {p}" for p in probs))
    return data


@dataclass(frozen=True)
class Config:
    root: Path
    data: dict[str, Any]
    shared: dict[str, Any]
    exists: bool

    def __getitem__(self, key: str) -> Any:
        return self.data[key]

    def get(self, dotted: str, default: Any = None) -> Any:
        cur: Any = self.data
        for part in dotted.split("."):
            if not isinstance(cur, dict) or part not in cur:
                return default
            cur = cur[part]
        return cur

    def table(self, key: str) -> dict[str, Any]:
        return section_table(self.data, key)

    @property
    def overrides(self) -> dict[str, Path]:
        raw = self.data.get("override") or {}
        return {k: (self.root / str(v)).resolve() for k, v in raw.items() if isinstance(v, str)} if isinstance(raw, dict) else {}


def root_of(start: Path | None = None) -> Path:
    here = (start or Path.cwd()).resolve()
    for d in (here, *here.parents):
        if (d / CONFIG).is_file():
            return d
    try:
        proc = subprocess.run(["git", "rev-parse", "--show-toplevel"], cwd=here, capture_output=True, text=True, check=False)
        if proc.returncode == 0 and proc.stdout.strip():
            return Path(proc.stdout.strip()).resolve()
    except OSError:
        pass
    return here


def find_root(explicit: str | Path | None = None) -> Path:
    if explicit is not None:
        return Path(explicit).resolve()
    return Path(env_root).resolve() if (env_root := os.environ.get("SERT_ROOT", "").strip()) else root_of()


def command(sub: str = "") -> str:
    return f"{'python3 tools/sert.py' if os.environ.get('SERT_ROOT') else 'sert'} {sub}".strip()


def load(root: Path | None = None, *, require: bool = False) -> Config:
    resolved = find_root(root)
    cfg_path, local_path = resolved / CONFIG, resolved / LOCAL
    exists = cfg_path.is_file()
    if require and not exists:
        raise SertError(f"no {CONFIG} in {resolved} (run `{command('init')}`)")
    shared = _read_toml(cfg_path, CONFIG) if exists else {}
    local = _read_toml(local_path, LOCAL) if local_path.is_file() else {}
    return Config(resolved, merge(shared, local), shared, exists)


def section_table(cfg: Any, key: str) -> dict[str, Any]:
    if isinstance(cfg, Config):
        return cfg.table(key)
    if isinstance(cfg, dict):
        val = cfg.get(key)
        if val is None:
            return {}
        if not isinstance(val, dict):
            raise SertError(f"[{key}] must be a table")
        return val
    return {}


def from_args(args: Any, *, require: bool = False) -> Config:
    return load(getattr(args, "root", None), require=require)
