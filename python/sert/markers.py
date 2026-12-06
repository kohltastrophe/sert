"""Lightweight parser for `[sert-<kind>]` output markers (zero Studio/driver dependencies)."""

from __future__ import annotations

from dataclasses import dataclass, field
import json
import math
import re

MARKER = re.compile(r"^\s*\[sert-([a-z]+)(?::([^\]\s]+))?\] ?(.*)$")
LIST_END = re.compile(r"^end (\d+)$")
PHASE = re.compile(r"^(\S+) (\S+) (\d+)$")
ITER = re.compile(r"^(\S+) (\d+) (begin|end(?: (.*))?)$")
FRAME = re.compile(r"^(?:(\w+) )?(\d+(?:\.\d+)?)(?: ?ms)?$")
FILE = re.compile(r"^([^|]*)\|(.*)\|(\d+)$")
SEED_RUN = re.compile(r"^run (\d+)$")
SEED_SHUFFLE = re.compile(r"^shuffle (\d+)$")
SEED_TEST = re.compile(r"^(.*)\|(\d+)$")
VERDICT = "[sert-verdict]"
SKIP_REASONS = ("explicit", "roblox", "server", "client")
_MISSING = object()


def split(line: str):
    m = MARKER.match(line)
    return (m.group(1), m.group(2), m.group(3).rstrip("\r")) if m else None


def _json(payload: str):
    try:
        return json.loads(payload)
    except ValueError:
        return None


def is_wrapper(value) -> bool:
    return isinstance(value, dict) and "ok" in value and set(value) <= {"ok", "value", "error"}


def normalize_test(value: dict) -> dict:
    test = {**value, "status": str(value.get("status", ""))}
    if "message" not in test:
        for k in ("error", "err"):
            if k in test:
                test["message"] = test[k]
                break
    try:
        test["ms"] = int(round(float(test.get("ms") or 0)))
    except (TypeError, ValueError):
        test["ms"] = 0
    return test


@dataclass
class Parsed:
    listed: list[dict] = field(default_factory=list)
    list_places: list[dict] = field(default_factory=list)
    list_total: int | None = None
    files: list[dict] = field(default_factory=list)
    tests: list[dict] = field(default_factory=list)
    run_seed: int | None = None
    shuffle_seed: int | None = None
    seeds: dict[str, int] = field(default_factory=dict)
    phases: dict[str, int] = field(default_factory=dict)
    iterations: list[dict] = field(default_factory=list)
    frame: float | None = None
    frames: dict[str, float] = field(default_factory=dict)
    done: list = field(default_factory=list)
    verdicts: list = field(default_factory=list)
    x: list[tuple[str, str]] = field(default_factory=list)
    outcomes: list = field(default_factory=list)
    run_ids: list[str] = field(default_factory=list)
    skipped_by_reason: dict[str, int] = field(default_factory=lambda: {r: 0 for r in SKIP_REASONS})
    zero_assertion_tests: list[str] = field(default_factory=list)
    flaky_tests: list[str] = field(default_factory=list)
    tautologies: list[dict] = field(default_factory=list)
    snapshots: list[dict] = field(default_factory=list)
    regressions: list[dict] = field(default_factory=list)
    benchmarks: list[dict] = field(default_factory=list)

    @property
    def catalogue(self) -> list[dict] | None:
        if self.list_total is None or self.list_total != len(self.listed):
            return None
        sides = {}
        for e in self.files:
            if e["file"] != "*":
                sides.setdefault(e["file"], e["side"])
        return [
            {**t, "side": side} if (side := (self.list_places[i] if i < len(self.list_places) else {}).get(t["file"]) or sides.get(t["file"])) is not None else dict(t)
            for i, t in enumerate(self.listed)
        ]

    @property
    def verdict(self) -> dict | None:
        for v in reversed(self.verdicts):
            if isinstance(v, dict) and not is_wrapper(v):
                return v
        for v in reversed(self.verdicts):
            if is_wrapper(v) and isinstance(v.get("value"), dict) and "counts" in v["value"]:
                return v["value"]
        return None

    @property
    def results(self) -> dict | None:
        if (v := self.verdict) is not None:
            if isinstance(c := v.get("counts"), dict):
                return {**{k: x for k, x in v.items() if k not in ("passed", "failed")}, **{k: c.get(k, 0) for k in ("passed", "failed", "skipped", "todo", "total")}, "verdictPassed": v.get("passed")}
            if isinstance(v.get("passed"), int) and not isinstance(v.get("passed"), bool):
                return dict(v)
        return next((v for v in reversed(self.done) if isinstance(v, dict) and not is_wrapper(v)), None)

    def per_iteration(self) -> list[list[dict]]:
        return [it["tests"] for it in self.iterations] if self.iterations else [self.tests]


def iteration_summary(deltas: dict) -> str:
    c = {k: sum(v for d in deltas.values() if isinstance(d, dict) and isinstance(v := d.get(k), int) and not isinstance(v, bool)) for k in ("passed", "failed", "skipped", "todo", "total")}
    return f"FAILED {c['failed']} of {c['total']}" if c["failed"] else f"PASSED {c['passed']}/{c['total']}"


def _extract_outcome_field(obj: dict, key: str):
    target = obj["value"] if key not in obj and isinstance(obj.get("value"), dict) and "counts" in obj["value"] else obj
    for container in (target, target.get("counts")):
        if isinstance(container, dict) and key in container:
            val = container[key]
            return val["value"] if isinstance(val, dict) and set(val) <= {"ok", "value", "error"} and "value" in val else val
    return _MISSING


def parse(output: str, on_marker=None) -> Parsed:
    parsed, cur_iter, place, by_n, after_list_end = Parsed(), None, {}, {}, False
    x_buckets = {"snapshot": parsed.snapshots, "regression": parsed.regressions, "bench": parsed.benchmarks}
    for line in output.split("\n"):
        found = split(line)
        listed, after_list_end = after_list_end, False
        if found is None:
            continue
        kind, tag, payload = found
        if kind == "list":
            if m := LIST_END.match(payload):
                after_list_end, parsed.list_total, place = True, (parsed.list_total or 0) + int(m.group(1)), {}
            elif "|" in payload:
                f, _, name = payload.partition("|")
                parsed.listed.append({"file": f, "name": name}); parsed.list_places.append(place)
        elif kind == "file" and (m := FILE.match(payload)):
            parsed.files.append({"side": m.group(1), "file": m.group(2), "ms": int(m.group(3))})
            if m.group(2) != "*":
                place = {**place, m.group(2): m.group(1)}
        elif kind == "test" and isinstance(val := _json(payload), dict) and "name" in val:
            test = normalize_test(val)
            if cur_iter is not None:
                test["iteration"] = cur_iter["n"]; cur_iter["tests"].append(test)
            parsed.tests.append(test)
        elif kind == "seed":
            if m := SEED_RUN.match(payload):
                parsed.run_seed = int(m.group(1)) if parsed.run_seed is None else parsed.run_seed
            elif m := SEED_SHUFFLE.match(payload):
                parsed.shuffle_seed = int(m.group(1)) if parsed.shuffle_seed is None else parsed.shuffle_seed
            elif m := SEED_TEST.match(payload):
                parsed.seeds[m.group(1)] = int(m.group(2))
        elif kind == "phase" and (m := PHASE.match(payload)):
            parsed.phases.setdefault(f"{m.group(1)}.{m.group(2)}", int(m.group(3)))
        elif kind == "iter" and (m := ITER.match(payload)):
            where, n, rest, delta = m.group(1), int(m.group(2)), m.group(3), m.group(4)
            if rest == "begin":
                cur_iter = by_n.setdefault(n, {"n": n, "summary": "", "tests": [], "deltas": {}})
                if cur_iter not in parsed.iterations:
                    parsed.iterations.append(cur_iter)
            else:
                if (it := by_n.get(n)) is not None:
                    it["deltas"][where] = _json(delta or ""); it["summary"] = iteration_summary(it["deltas"])
                cur_iter = None
        elif kind == "frame" and (m := FRAME.match(payload.strip())):
            num = float(m.group(2))
            vnum, key = (int(num) if num.is_integer() else num), (m.group(1) or "run")
            parsed.frames[key] = vnum
            if key == "run":
                parsed.frame = vnum
        elif kind in ("done", "verdict", "result"):
            val = _json(payload)
            (parsed.done if kind == "done" else parsed.verdicts).append(val)
            if val is not None and not (kind == "done" and listed):
                parsed.outcomes.append(val)
        elif kind == "run" and tag in ("start", "end") and payload.strip():
            parsed.run_ids.append(payload.strip())
        elif kind == "x" and tag:
            parsed.x.append((tag, payload))
            if tag in x_buckets and isinstance(val := _json(payload), dict):
                x_buckets[tag].append(val)
            if on_marker is not None:
                on_marker(tag, payload)

    verdict = parsed.verdict
    for src in ([verdict] if verdict is not None else []) + [d for d in parsed.done if isinstance(d, dict)]:
        if isinstance(src.get("seeds"), dict):
            for name, sd in src["seeds"].items():
                if isinstance(sd, int) and not isinstance(sd, bool):
                    parsed.seeds.setdefault(name, sd)
    if verdict is not None and parsed.run_seed is None and isinstance(verdict.get("seed"), int):
        parsed.run_seed = verdict["seed"]
    done_dicts = [inner for item in parsed.done if isinstance(inner := (item.get("value") if is_wrapper(item) else item), dict)]
    srcs = lambda k: [verdict] if verdict is not None and _extract_outcome_field(verdict, k) is not _MISSING else done_dicts
    for src in srcs("skippedByReason"):
        if isinstance(raw := _extract_outcome_field(src, "skippedByReason"), dict):
            for r, c in raw.items():
                if isinstance(r, str) and isinstance(c, int) and not isinstance(c, bool):
                    parsed.skipped_by_reason[r] = parsed.skipped_by_reason.get(r, 0) + c
    for key, dest, et in (("zeroAssertionTests", parsed.zero_assertion_tests, str), ("flakyTests", parsed.flaky_tests, str), ("tautologies", parsed.tautologies, dict)):
        for src in srcs(key):
            if isinstance(raw := _extract_outcome_field(src, key), list):
                dest.extend(dict(x) if et is dict else x for x in raw if isinstance(x, et))
    for test in parsed.tests:
        if test["status"] == "fail" and test["name"] in parsed.seeds and "seed" not in test:
            test["seed"] = parsed.seeds[test["name"]]
    return parsed


def _number(v) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def failure(value, depth: int = 0) -> str | None:
    if value is False:
        return "false"
    if not isinstance(value, dict):
        return None
    for k in ("ok", "success", "passed"):
        if value.get(k) is False:
            return f"{k}=false"
    if _number(failed := value.get("failed")) and failed > 0:
        return f"failed={json.dumps(failed)}"
    if isinstance(value.get("passed"), bool) and isinstance(value.get("counts"), dict):
        if not value.get("listed") and (why := failure(value["counts"], depth + 1)):
            return why
    elif "passed" in value and "failed" in value:
        counts = (value.get("passed"), value.get("failed"))
        if any(not _number(n) or (isinstance(n, float) and not math.isfinite(n)) or n < 0 or n % 1 != 0 for n in counts):
            return "invalid test counts"
        if sum(counts) == 0:
            return "no tests executed"
    if "value" in value:
        return "result nested too deeply" if depth >= 64 else failure(value["value"], depth + 1)
    return None


def reports_failure(value) -> bool:
    return failure(value) is not None
