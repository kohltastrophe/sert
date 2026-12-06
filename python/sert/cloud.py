"""`sert cloud`: build the test place, upload it as a saved version, and run Luau specs in parallel Open Cloud tasks."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import datetime
import email.utils
import http.client
import io
import json
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

from sert import agent, config as sert_config, markers, util
from sert.util import FAILED, INFRA, INTERRUPTED, OK, TIMEOUT, SertError, add_format_args, build_place, expand_globs, luau_string, note, worst

DEFAULT_BASE_URL, USER_AGENT = "https://apis.roblox.com", "sert-cloud/1"
ENV = (("ROBLOX_API_KEY",), ("ROBLOX_UNIVERSE_ID", "ROBLOX_TEST_UNIVERSE_ID"), ("ROBLOX_PLACE_ID", "ROBLOX_TEST_PLACE_ID"))
TASK_LIMIT, QUEUE_ALLOWANCE, SHARD_LIMIT, MAX_PARALLEL_SHARDS, DEFAULT_JOBS = 300, 300, 120, 10, 8
MAX_SCRIPT_BYTES, RATE_LIMIT_ATTEMPTS, TRANSIENT_RETRIES, MAX_RETRY_DELAY, POLL_START, POLL_MAX = 4 * 1024 * 1024, 6, 3, 120.0, 2.0, 5.0
IDEMPOTENT, FINAL_STATES = frozenset({"GET", "HEAD", "PUT", "DELETE"}), frozenset({"COMPLETE", "FAILED", "CANCELLED"})
PLACE_CONTENT_TYPES, LOG_PREFIXES, DIRECTIVE = {".rbxl": "application/octet-stream", ".rbxlx": "application/xml"}, {"WARNING": "!! [WARNING] ", "ERROR": "!! [ERROR] "}, re.compile(r"^\s*--!")
DEFAULT_CLOUD_SPECS, SHARD_KEYS = ("test/**/*.spec.luau", "tests/**/*.spec.luau"), ("name", "only", "except")
ZERO_BOILERPLATE_CLOUD_SCRIPT = '--!strict\nlocal ReplicatedStorage = game:GetService("ReplicatedStorage")\nlocal lib = ReplicatedStorage:FindFirstChild("sert") or ReplicatedStorage:FindFirstChild("__sert_lib")\nif lib == nil then error("sert cloud: ReplicatedStorage.sert not found in place", 0) end\nlocal Runner = require(lib:WaitForChild("roblox"):WaitForChild("Runner")) :: any\nlocal cfgMod = ReplicatedStorage:FindFirstChild("__sert_config")\nlocal cfg = if cfgMod ~= nil and cfgMod:IsA("ModuleScript") then require(cfgMod) :: any else nil\nif Runner.cloud ~= nil then return Runner.cloud(cfg) end\nreturn Runner.runOnce(cfg, {})\n'
SLEEP, CLOCK, _TLS = time.sleep, time.monotonic, threading.local()


class ApiError(SertError):
    def __init__(self, message, status=None): super().__init__(message, INFRA); self.status = status


class GiveUp(SertError):
    def __init__(self, message): super().__init__(message, TIMEOUT)


def lua_strings(values) -> str:
    return "{ " + ", ".join(luau_string(str(v)) for v in values) + " }"


def normalize_shards(shards) -> list[dict]:
    if shards is not None and not isinstance(shards, list): raise SertError("[cloud].shards must be a list")
    out = []
    for shard in shards or []:
        if isinstance(shard, str) and shard: out.append({"name": shard})
        elif isinstance(shard, dict) and isinstance(shard.get("name"), str) and shard["name"]:
            if unknown := sorted(set(shard) - set(SHARD_KEYS)): raise SertError(f"[cloud].shards: {shard['name']}: unknown key(s) {', '.join(unknown)} (known: {', '.join(SHARD_KEYS)})")
            if shard.get("only") is not None and shard.get("except") is not None: raise SertError(f"[cloud].shards: {shard['name']} gives both `only` and `except`")
            entry: dict = {"name": shard["name"]}
            for k in ("only", "except"):
                if (v := shard.get(k)) is not None:
                    if not isinstance(v, list) or not all(isinstance(p, str) and p for p in v): raise SertError(f"[cloud].shards: {shard['name']}.{k} must be a list of non-empty prefix strings")
                    entry[k] = list(v)
            out.append(entry)
        else: raise SertError(f"[cloud].shards: not a name or a {{name, only?, except?}} table: {shard!r}")
    if len({s["name"] for s in out}) != len(out): raise SertError(f"[cloud].shards: repeated names in {[s['name'] for s in out]}")
    return out


def shard_info(shards: list[dict], index: int, limit: float) -> dict:
    s = shards[index]
    info: dict = {"name": s["name"], "index": index + 1, "count": len(shards), "runLimit": limit}
    if "only" in s: info["only"] = list(s["only"])
    elif "except" in s: info["except"] = list(s["except"])
    elif any("only" in o for o in shards): info["except"] = [p for o in shards if "only" in o for p in o["only"]]
    return info


def shard_statement(info: dict) -> str:
    fields = [f"name = {luau_string(info['name'])}", f"index = {info['index']}", f"count = {info['count']}", f"runLimit = {info['runLimit']:g}", *(f"{k} = {lua_strings(info[k])}" for k in ("only", "except") if k in info)]
    return f'local SERT_SHARD = {luau_string(info["name"])} local SERT_SHARD_INFO = {{ {", ".join(fields)} }} pcall(rawset, _G, "__SERT_SHARD", SERT_SHARD_INFO) '


def inject_shard(source: str, info: dict) -> str:
    stmt, lines, at = shard_statement(info), source.split("\n"), 0
    while at < len(lines) and DIRECTIVE.match(lines[at]): at += 1
    if at == len(lines): return source + ("" if not source or source.endswith("\n") else "\n") + stmt.rstrip() + "\n"
    lines[at] = stmt + lines[at]
    return "\n".join(lines)


def redact(text, secret) -> str:
    return str(text).replace(secret, "[REDACTED]") if secret else str(text)


def checked_url(url: str):
    try: parts = urllib.parse.urlsplit(url); port = parts.port
    except ValueError: raise SertError("invalid endpoint URL") from None
    if parts.scheme not in ("https", "http") or not parts.hostname or parts.username is not None or parts.password is not None or parts.fragment or (parts.scheme == "http" and parts.hostname not in ("localhost", "127.0.0.1", "::1")):
        raise SertError("endpoint must use HTTPS (HTTP only for loopback tests), without credentials or a fragment")
    return parts.scheme, parts.hostname, port or (443 if parts.scheme == "https" else 80)


def retry_after(value) -> float | None:
    if not value: return None
    try: sec = float(value.strip())
    except ValueError:
        try:
            dt = email.utils.parsedate_to_datetime(value)
            sec = (dt.replace(tzinfo=datetime.timezone.utc) if dt.tzinfo is None else dt).timestamp() - time.time()
        except (TypeError, ValueError, AttributeError, OverflowError): return None
    return None if sec != sec else min(max(sec, 0.0), MAX_RETRY_DELAY)


def error_detail(body: bytes, secret=None) -> str:
    text = body.decode("utf-8", "replace").strip()
    try: data = json.loads(text)
    except ValueError: data = None
    if isinstance(data, dict):
        first = errs[0] if isinstance(errs := data.get("errors"), list) and errs and isinstance(errs[0], dict) else {}
        if msg := next((x for x in (data.get("message"), first.get("message"), data.get("error")) if isinstance(x, str) and x), None):
            text = f"{code}: {msg}" if isinstance(code := data.get("code"), str) and code else msg
    return redact(text, secret)[:500] or "(empty response body)"


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl): return None


class Client:
    def __init__(self, api_key: str, base_url: str = DEFAULT_BASE_URL):
        if not api_key or any(not 33 <= ord(c) <= 126 for c in api_key): raise SertError("ROBLOX_API_KEY is empty, or holds whitespace or non-ASCII characters")
        self.key, self.base_url = api_key, base_url.rstrip("/")
        self.origin, self.opener = checked_url(self.base_url), urllib.request.build_opener(_NoRedirect)

    def request(self, method: str, path: str, *, json_body=None, data: bytes | None = None, content_type: str | None = None, timeout: float = 120) -> dict:
        url = path if path.startswith(("http://", "https://")) else self.base_url + path
        if checked_url(url) != self.origin: raise SertError("refusing to send the API key outside the configured API origin")
        if json_body is not None: data, content_type = json.dumps(json_body).encode("utf-8"), "application/json"
        headers, where, rl, tr = {"User-Agent": USER_AGENT, "Accept": "application/json", "x-api-key": self.key, **({"Content-Type": content_type} if content_type else {})}, f"{method} {urllib.parse.urlsplit(url).path}", 0, 0
        while True:
            try:
                with self.opener.open(urllib.request.Request(url, data=data, headers=headers, method=method), timeout=timeout) as resp: body = resp.read()
                break
            except urllib.error.HTTPError as err:
                status = err.code
                try: body = err.read()
                except (OSError, http.client.HTTPException): body = b""
                finally: err.close()
                detail, wait = error_detail(body, self.key), retry_after(err.headers.get("Retry-After") if err.headers else None)
                if status == 429:
                    rl += 1
                    if rl >= RATE_LIMIT_ATTEMPTS: raise ApiError(f"{where} was rate limited (HTTP 429) {rl} times: {detail} (429 also means the place already has 10 unfinished tasks)", status)
                    delay = wait if wait is not None else min(2.0**rl, MAX_RETRY_DELAY)
                elif status >= 500 and method in IDEMPOTENT:
                    tr += 1
                    if tr > TRANSIENT_RETRIES: raise ApiError(f"{where} failed with HTTP {status} after {tr} attempts: {detail}", status)
                    delay = wait if wait is not None else 2.0 ** (tr - 1)
                else:
                    hint = " (check the API key, its permissions for this universe and place, and its IP allowlist)" if status in (401, 403) else ""
                    raise ApiError(f"{where} failed with HTTP {status}: {detail}{hint}{'; not retried, since it may have been processed' if status >= 500 else ''}", status)
                reason = f"HTTP {status}"
            except (urllib.error.URLError, OSError, http.client.HTTPException) as err:
                reason = redact(f"connection error ({getattr(err, 'reason', None) or err})", self.key)
                if "certificate verify failed" in reason: raise SertError(f"{where}: {reason}; Python may need its certificates installed") from None
                if method not in IDEMPOTENT: raise ApiError(f"{where} failed: {reason}; not retried, since it may have been processed") from None
                tr += 1
                if tr > TRANSIENT_RETRIES: raise ApiError(f"{where} failed after {tr} attempts: {reason}") from None
                delay = 2.0 ** (tr - 1)
            note(f"{where}: {reason}; retrying in {delay:g} s", err=getattr(_TLS, "err", None) or sys.stderr)
            SLEEP(delay)
        if not body.strip(): return {}
        try: result = json.loads(body)
        except ValueError: raise ApiError(f"{where} returned a response that is not JSON") from None
        if not isinstance(result, dict): raise ApiError(f"{where} returned JSON that is not an object")
        return result


def upload_place(client: Client, universe: str, place: str, path: str, *, quiet: bool = False) -> int:
    if (ext := os.path.splitext(path)[1].lower()) not in PLACE_CONTENT_TYPES: raise SertError(f"the place must be a .rbxl or .rbxlx file: {path}")
    body = Path(path).read_bytes()
    ver = client.request("POST", f"/universes/v1/{universe}/places/{place}/versions?versionType=Saved", data=body, content_type=PLACE_CONTENT_TYPES[ext], timeout=300).get("versionNumber")
    if not isinstance(ver, int) or isinstance(ver, bool) or ver < 1: raise ApiError("the upload response did not include a versionNumber")
    if not quiet: print(f"uploaded {len(body)} bytes as saved version {ver}", flush=True)
    return ver


def create_task(client: Client, universe: str, place: str, version: int | None, script: str, timeout: int = TASK_LIMIT) -> dict:
    if len(script.encode("utf-8")) > MAX_SCRIPT_BYTES: raise SertError(f"the script is larger than the 4 MB limit ({MAX_SCRIPT_BYTES} bytes)")
    parent = f"/cloud/v2/universes/{universe}/places/{place}" + (f"/versions/{version}" if version is not None else "")
    task = client.request("POST", parent + "/luau-execution-session-tasks", json_body={"script": script, "timeout": f"{int(timeout)}s"})
    if not isinstance(task.get("path"), str): raise ApiError("the create task response did not include a task path")
    return task


def task_url(path: str) -> str:
    return "/cloud/v2/" + urllib.parse.quote(path.lstrip("/"), safe="/")


def cancel_task(client: Client, path: str) -> bool:
    try: client.request("POST", task_url(path) + ":cancel", json_body={}, timeout=15); return True
    except SertError as err: note(f"warning: could not cancel task {path}: {redact(err, client.key)}", err=getattr(_TLS, "err", None) or sys.stderr); return False


def wait_for_task(client: Client, task: dict, give_up_after: float) -> dict:
    deadline, delay = CLOCK() + give_up_after, POLL_START
    while True:
        if (state := task.get("state")) in FINAL_STATES: return task
        if state not in ("QUEUED", "PROCESSING"): raise ApiError(f"unexpected task state {state!r}")
        if (rem := deadline - CLOCK()) <= 0: raise GiveUp(f"task {task['path']} still {state} after {give_up_after:g} s; giving up on it")
        SLEEP(min(delay, rem)); delay = min(delay * 1.5, POLL_MAX)
        task = client.request("GET", task_url(task["path"]))


def get_logs(client: Client, path: str) -> list[dict]:
    base, msgs, token, seen = task_url(path) + "/logs?view=STRUCTURED&maxPageSize=10000", [], "", set()
    while True:
        page = client.request("GET", base + (f"&pageToken={urllib.parse.quote(token, safe='')}" if token else ""))
        for entry in (e for e in (page.get("luauExecutionSessionTaskLogs") or ()) if isinstance(e, dict)):
            seen_s: dict[str, int] = {}
            for item in (x for x in (entry.get("structuredMessages") or ()) if isinstance(x, dict)):
                txt = str(item.get("message", "")); seen_s[txt] = seen_s.get(txt, 0) + 1
                msgs.append({"messageType": str(item.get("messageType") or "OUTPUT"), "message": txt})
            for text in entry.get("messages") or ():
                if seen_s.get(txt := str(text), 0) > 0: seen_s[txt] -= 1
                else: msgs.append({"messageType": "OUTPUT", "message": txt})
        token = page.get("nextPageToken") or ""
        if not isinstance(token, str) or token in seen: raise ApiError("invalid or repeated log page token")
        if not token: return msgs
        seen.add(token)


def format_log(entry: dict) -> str:
    kind, msg = entry.get("messageType") or "OUTPUT", str(entry.get("message", "")).replace("\r\n", "\n").rstrip("\n")
    prefix = LOG_PREFIXES.get(kind, "" if kind == "OUTPUT" else f"[{kind}] ")
    return prefix + msg.replace("\n", "\n" + ("    " if prefix else ""))


def task_seconds(task: dict) -> float | None:
    _ts = lambda s: datetime.datetime.fromisoformat(f"{m.group(1)}.{(m.group(2) or '0')[:6].ljust(6, '0')}{'+00:00' if m.group(3) == 'Z' else m.group(3)}") if (m := re.match(r"^(.*?T\d\d:\d\d:\d\d)(?:\.(\d+))?(Z|[+-]\d\d:\d\d)$", s or "")) else None
    c, u = _ts(task.get("createTime")), _ts(task.get("updateTime"))
    return (u - c).total_seconds() if c and u else None


def sert_results(lines: list[str]) -> list:
    return markers.parse("\n".join(lines)).outcomes


def classify(task: dict, lines: list[str]) -> tuple[int, str]:
    state, err = task.get("state"), task.get("error") if isinstance(task.get("error"), dict) else {}
    if state == "COMPLETE":
        res = (task.get("output") or {}).get("results") if isinstance(task.get("output"), dict) else None
        first = res[0] if isinstance(res, list) and res else None
        if why := (markers.failure(first) or next((r for item in sert_results(lines) if (r := markers.failure(item))), None)):
            return FAILED, f"COMPLETE, but the result reports failure ({why})"
        return OK, "COMPLETE"
    if state == "FAILED":
        code, msg = err.get("code") or "UNKNOWN_ERROR", (str(err.get("message") or "").strip().splitlines() or ["(no message)"])[0]
        return (FAILED if code == "SCRIPT_ERROR" else (TIMEOUT if code == "DEADLINE_EXCEEDED" else INFRA)), f"{'TIMED OUT' if code == 'DEADLINE_EXCEEDED' else 'FAILED'}, {code}: {msg}"
    return INFRA, ("CANCELLED" if state == "CANCELLED" else (f"still {state} (gave up waiting)" if state in ("QUEUED", "PROCESSING") else f"unexpected task state {state!r}"))


def _write_cloud_junit(root: str, junit_arg: str | None, verdicts: list[dict]) -> None:
    if not junit_arg: return
    from sert import run as run_mod
    entries, tests = [], []
    for item in verdicts:
        label, raw_out, vstr, code = str(item.get("label") or "cloud"), str(item.get("_output") or ""), str(item.get("verdict") or ""), int(item.get("exit") or 0)
        out = f"{raw_out}\n{vstr}".strip() if (code != 0 and vstr and vstr not in raw_out) else (raw_out or vstr)
        tests.extend({"file": label, "entry": label, **t} for t in (markers.parse(raw_out).tests if raw_out else ()))
        entries.append(run_mod.EntryRun(entry=label, code=code, seconds=float(item.get("seconds") or 0.0), output=out, timed_out=(code == TIMEOUT)))
    run_mod.write_junit_file(root, junit_arg, run_mod.RunResult(status=worst([e.code for e in entries]) if entries else 0, entries=entries, tests=tests))


def _emit_cloud_error(fmt: str, code: int, message: str) -> int:
    if fmt == "json": print(agent.json_dumps_compact(agent.json_envelope("cloud", code, errors=[message])), flush=True)
    elif fmt == "agent": print(f"FAIL cloud {message}", flush=True)
    else: note(f"sert cloud: {message}")
    return code


def run_task(client: Client, universe: str, place: str, version: int | None, source: str, label: str) -> dict:
    out, err_out, fmt, limit_sec = getattr(_TLS, "out", None) or sys.stdout, getattr(_TLS, "err", None) or sys.stderr, getattr(_TLS, "fmt", "human"), int(getattr(_TLS, "task_timeout", None) or TASK_LIMIT)
    task = create_task(client, universe, place, version, source, timeout=limit_sec)
    path = task["path"]
    if cb := getattr(_TLS, "on_created", None): _TLS.on_created = None; cb()
    print(f"[{label}] task {path} created", file=out, flush=True)
    finished = task.get("state") in FINAL_STATES
    try:
        try: task = wait_for_task(client, task, limit_sec + QUEUE_ALLOWANCE); finished = task.get("state") in FINAL_STATES
        except GiveUp as err:
            note(f"[{label}] {err}", err=err_out)
            return {"label": label, "exit": TIMEOUT, "verdict": str(err), "seconds": None, "path": path, "_output": ""}
    finally:
        if not finished: cancel_task(client, path)
    lines = [format_log(e) for e in get_logs(client, path)]
    for ln in lines: print(ln, file=out)
    if (seconds := task_seconds(task)) is not None:
        print(f"[{label}] task took {seconds:.1f} s of its {limit_sec} s limit (budget {limit_sec // 2} s)", file=out)
        if seconds > limit_sec / 2:
            slow = f"Luau task {label} took {seconds:.0f} s, over half its {limit_sec} s limit: split its shard or speed it up before it times out"
            if fmt != "human" or not util.annotate("warning", slow, out=out): print(f"warning: {slow}", file=err_out if fmt != "human" else out)
    code, verdict = classify(task, lines)
    print(f"[{label}] {verdict}", file=err_out if code else out, flush=True)
    return {"label": label, "exit": code, "verdict": verdict, "seconds": seconds, "path": path, "_output": "\n".join(lines)}


def add_arguments(p: argparse.ArgumentParser) -> None:
    for flags, kw in (
        (("--project",), dict(help="Rojo project that builds the place")),
        (("--script",), dict(help="Luau file to run as the task")),
        (("--place",), dict(metavar="FILE", help="upload this .rbxl/.rbxlx instead of building")),
        (("--place-version",), dict(type=int, metavar="N", help="run against this uploaded place version")),
        (("--output",), dict(metavar="FILE", help="write the built place here and keep it")),
        (("--shard",), dict(action="append", default=[], metavar="NAME", help="only this shard of [cloud].shards; repeatable")),
        (("-j", "--jobs"), dict(type=int, default=None, metavar="N", help=f"parallel shard tasks (default {DEFAULT_JOBS}, max {MAX_PARALLEL_SHARDS})")),
        (("--timeout",), dict(type=int, default=None, metavar="S", help=f"per-task Open Cloud timeout in seconds (default {TASK_LIMIT})")),
        (("--json-out",), dict(metavar="FILE", help="write the tasks' verdicts as JSON")),
        (("--junit",), dict(metavar="FILE", help="write a JUnit XML report")),
        (("--unsharded",), dict(action="store_true", help="run the script once, ignoring [cloud].shards")),
        (("--dry-run",), dict(action="store_true", help="build the place and print each shard's statement")),
        (("--emit",), dict(metavar="DIR", help="with --dry-run: write each shard's script into DIR")),
    ):
        p.add_argument(*flags, **kw)
    add_format_args(p)


def add_parser(subparsers) -> argparse.ArgumentParser:
    p = subparsers.add_parser("cloud"); add_arguments(p); p.set_defaults(func=main); return p


def main(args, env=None) -> int:
    env = os.environ if env is None else env
    fmt, root = agent.output_format(args, env=env), str(sert_config.find_root(getattr(args, "root", None)))
    try:
        cfg = sert_config.load(root)
        from sert import fetch
        fetch.refresh_overrides(cfg); fetch.ensure_fetched(cfg)
        return execute(root, cfg.get("cloud") or {}, args, env)
    except SertError as err:
        return _emit_cloud_error(fmt, err.code, redact(err, env.get("ROBLOX_API_KEY")))


def built_place(root: str, conf: dict, args, *, synthesized_specs: list[str] | None = None):
    project = getattr(args, "project", None) or conf.get("project") or (next((c for c in ("test/default.project.json", "default.project.json") if os.path.isfile(os.path.join(root, c))), None) if synthesized_specs else None)
    if not project: note("sert cloud: no project: pass --project or set [cloud].project (or pass --place or --place-version)"); return INFRA
    output_arg, tmp = getattr(args, "output", None), tempfile.mkdtemp(prefix="sert-cloud-")
    place_file, eff_proj = (os.path.join(root, output_arg) if output_arg else os.path.join(tmp, "place.rbxl")), project
    if synthesized_specs:
        from sert.studio import synthesize_rojo_overlay
        if ov := synthesize_rojo_overlay(root, project if os.path.isabs(project) else os.path.join(root, project), synthesized_specs, os.path.join(tmp, "studio-overlay"), include_runners=False): eff_proj = ov[0]
    if build_place(root, eff_proj, place_file) is None: shutil.rmtree(tmp, ignore_errors=True); return INFRA
    if output_arg: shutil.rmtree(tmp, ignore_errors=True); tmp = None
    return place_file, tmp


def _capture_err_if_quiet(fmt: str, fn):
    if fmt == "human": return fn(), ""
    buf, old = io.StringIO(), sys.stderr
    sys.stderr = buf
    try: return fn(), buf.getvalue().strip().removeprefix("sert cloud: ")
    finally: sys.stderr = old


def prepare(root: str, conf: dict, args):
    script, syn_specs = getattr(args, "script", None) or conf.get("script"), None
    if not script:
        raw = conf.get("specs")
        pats = [raw] if isinstance(raw, str) else (list(raw) if isinstance(raw, list) else list(DEFAULT_CLOUD_SPECS))
        if not (disc := [str(p) for p in expand_globs(Path(root), pats, files=True)]): note("sert cloud: no script: pass --script or set [cloud].script"); return INFRA
        script_path, source, syn_specs = os.path.join(root, "cloud.luau"), ZERO_BOILERPLATE_CLOUD_SCRIPT, disc
    else:
        script_path = os.path.join(root, script)
        try: source = Path(script_path).read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError) as err: note(f"sert cloud: cannot read {script_path}: {err}"); return INFRA
    shards, limit = normalize_shards(conf.get("shards")), float(conf.get("shard_limit", SHARD_LIMIT))
    if getattr(args, "unsharded", False):
        if args.shard: note("sert cloud: --shard and --unsharded exclude each other"); return INFRA
        shards = []
    if args.shard:
        if not shards: note("sert cloud: --shard: [cloud].shards names no shards"); return INFRA
        if unknown := sorted(set(args.shard) - {s["name"] for s in shards}): note(f"sert cloud: --shard: no shard named {', '.join(unknown)}"); return INFRA
    return script_path, source, shards, limit, syn_specs


def dry_run(root: str, conf: dict, args, source: str, script_path: str, shards: list[dict], limit: float, synthesized_specs: list[str] | None = None, *, fmt: str = "human") -> int:
    if args.place_version is None and not args.place:
        built, msg = _capture_err_if_quiet(fmt, lambda: built_place(root, conf, args, synthesized_specs=synthesized_specs))
        if isinstance(built, int): return _emit_cloud_error(fmt, built, msg or "build place failed") if fmt != "human" else built
        pf, tmp = built
        if fmt == "human": print(f"built {os.path.getsize(pf)} bytes; not uploaded (--dry-run)", flush=True)
        if tmp: shutil.rmtree(tmp, ignore_errors=True)
    if len(source.encode("utf-8")) > MAX_SCRIPT_BYTES: return _emit_cloud_error(fmt, INFRA, f"the script is larger than the 4 MB limit ({MAX_SCRIPT_BYTES} bytes)")
    tasks = [(os.path.basename(script_path), None, source)] if not shards else [(s["name"], info := shard_info(shards, i, limit), inject_shard(source, info)) for i, s in enumerate(shards) if not args.shard or s["name"] in args.shard]
    if emit_dir := (os.path.join(root, args.emit) if getattr(args, "emit", None) else None): os.makedirs(emit_dir, exist_ok=True)
    for label, info, text in tasks:
        if fmt == "human": print(f"[{label}] runs unchanged (no [cloud].shards)" if info is None else f"[{label}] {shard_statement(info).rstrip()}")
        if emit_dir: Path(emit_dir, label if label.endswith(".luau") else f"{label}.luau").write_text(text, encoding="utf-8")
    if args.json_out:
        jp = Path(root) / args.json_out; jp.parent.mkdir(parents=True, exist_ok=True)
        jp.write_text(json.dumps({"dryRun": True, "tasks": [{"label": l, "shard": i} for l, i, _ in tasks]}, indent=1) + "\n", encoding="utf-8")
    if fmt == "json": print(agent.json_dumps_compact(agent.json_envelope("cloud", OK, summary={"dry_run": True, "tasks": len(tasks)}, data={"dry_run": True, "tasks": [{"label": l, "shard": i} for l, i, _ in tasks]})), flush=True)
    elif fmt == "agent": print(f"OK cloud dry_run=true tasks={len(tasks)}", flush=True)
    return OK


def _run_tasks_parallel(client: Client, universe: str, place: str, version: int | None, tasks: list[tuple[str, str]], *, key: str, jobs: int, task_timeout: int, fmt: str = "human") -> list[dict]:
    mk_err = lambda lb, ex, v: {"label": lb, "exit": ex, "verdict": v, "seconds": None, "path": None, "_output": ""}
    if len(tasks) <= 1 or jobs <= 1:
        verdicts, rl, saved = [], None, (getattr(_TLS, "task_timeout", None), getattr(_TLS, "out", None), getattr(_TLS, "err", None), getattr(_TLS, "fmt", None))
        _TLS.task_timeout, _TLS.fmt = task_timeout, fmt
        if fmt != "human": _TLS.out, _TLS.err = io.StringIO(), io.StringIO()
        try:
            for label, text in tasks:
                if rl is not None: verdicts.append(mk_err(label, INFRA, f"not run: {rl} was rate limited")); continue
                try: verdicts.append(run_task(client, universe, place, version, text, label))
                except SertError as err:
                    msg = redact(err, key)
                    if fmt == "human": note(f"sert cloud: [{label}] {msg}")
                    verdicts.append(mk_err(label, err.code, msg))
                    if isinstance(err, ApiError) and err.status == 429: rl = label
        finally:
            _TLS.task_timeout, _TLS.out, _TLS.err, _TLS.fmt = saved[0], saved[1], saved[2], saved[3] if saved[3] is not None else "human"
        return verdicts

    workers, cond, next_create, rl_by, interrupted = min(max(1, jobs), len(tasks), MAX_PARALLEL_SHARDS), threading.Condition(), 0, None, False
    def worker(idx: int, label: str, text: str) -> tuple[dict, str, str]:
        nonlocal next_create, rl_by
        with cond:
            while idx > next_create and rl_by is None and not interrupted: cond.wait()
            if interrupted: return mk_err(label, INTERRUPTED, "interrupted"), "", ""
            if rl_by is not None: return mk_err(label, INFRA, f"not run: {rl_by} was rate limited"), "", ""
        adv = False
        def mark_created():
            nonlocal adv, next_create
            if not adv:
                adv = True
                with cond: next_create = max(next_create, idx + 1); cond.notify_all()
        ob, eb = io.StringIO(), io.StringIO()
        _TLS.out, _TLS.err, _TLS.fmt, _TLS.task_timeout, _TLS.on_created = ob, eb, fmt, task_timeout, mark_created
        try: return run_task(client, universe, place, version, text, label), ob.getvalue(), eb.getvalue()
        except SertError as err:
            msg = redact(err, key); note(f"sert cloud: [{label}] {msg}", err=eb)
            if isinstance(err, ApiError) and err.status == 429:
                with cond: rl_by = rl_by or label; cond.notify_all()
            return mk_err(label, err.code, msg), ob.getvalue(), eb.getvalue()
        finally: mark_created(); _TLS.out = _TLS.err = _TLS.task_timeout = _TLS.on_created = None; _TLS.fmt = "human"

    ex = ThreadPoolExecutor(max_workers=workers)
    futs = [ex.submit(worker, i, l, t) for i, (l, t) in enumerate(tasks)]
    try: results = [f.result() for f in futs]
    except KeyboardInterrupt:
        interrupted = True
        with cond: cond.notify_all()
        for f in futs: f.cancel()
        ex.shutdown(wait=True, cancel_futures=True); raise
    ex.shutdown(wait=True)
    if fmt == "human":
        for _, os_, es_ in results:
            if os_: sys.stdout.write(os_); sys.stdout.flush()
            if es_: sys.stderr.write(es_); sys.stderr.flush()
    return [v for v, _, _ in results]


def execute(root: str, conf: dict, args, env) -> int:
    fmt = agent.output_format(args, env=env)
    jobs = int(getattr(args, "jobs", None) if getattr(args, "jobs", None) is not None else (conf.get("jobs") if conf.get("jobs") is not None else conf.get("max_workers", DEFAULT_JOBS)))
    if jobs < 1: return _emit_cloud_error(fmt, INFRA, "--jobs must be at least 1")
    task_timeout = int(getattr(args, "timeout", None) if getattr(args, "timeout", None) is not None else conf.get("timeout", TASK_LIMIT))
    if task_timeout < 1: return _emit_cloud_error(fmt, INFRA, "--timeout must be at least 1")
    if getattr(args, "dry_run", False):
        prep, msg = _capture_err_if_quiet(fmt, lambda: prepare(root, conf, args))
        return (_emit_cloud_error(fmt, prep, msg or "prepare failed") if fmt != "human" else prep) if isinstance(prep, int) else dry_run(root, conf, args, prep[1], prep[0], prep[2], prep[3], synthesized_specs=prep[4], fmt=fmt)
    if getattr(args, "emit", None): return _emit_cloud_error(fmt, INFRA, "--emit needs --dry-run")
    resolved = [next((env.get(a) for a in aliases if env.get(a)), None) for aliases in ENV]
    if missing := [a[0] for a, v in zip(ENV, resolved) if not v]: return _emit_cloud_error(fmt, INFRA, f"missing environment: {', '.join(missing)}")
    key, universe, place = resolved
    client = Client(key, env.get("ROBLOX_CLOUD_BASE_URL") or DEFAULT_BASE_URL)
    prep, msg = _capture_err_if_quiet(fmt, lambda: prepare(root, conf, args))
    if isinstance(prep, int): return _emit_cloud_error(fmt, prep, msg or "prepare failed") if fmt != "human" else prep
    script_path, source, shards, limit, syn_specs = prep
    version = args.place_version
    if version is None:
        place_file, tmp = (os.path.join(root, args.place), None) if args.place else (None, None)
        if place_file is None:
            built, bmsg = _capture_err_if_quiet(fmt, lambda: built_place(root, conf, args, synthesized_specs=syn_specs))
            if isinstance(built, int): return _emit_cloud_error(fmt, built, bmsg or "build place failed") if fmt != "human" else built
            place_file, tmp = built
        try: version = upload_place(client, universe, place, place_file, quiet=(fmt != "human"))
        finally:
            if tmp: shutil.rmtree(tmp, ignore_errors=True)
    tasks = [(s["name"], inject_shard(source, shard_info(shards, i, limit))) for i, s in enumerate(shards) if not args.shard or s["name"] in args.shard] if shards else [(os.path.basename(script_path), source)]
    try: verdicts = _run_tasks_parallel(client, universe, place, version, tasks, key=key, jobs=jobs, task_timeout=task_timeout, fmt=fmt)
    except KeyboardInterrupt: return _emit_cloud_error(fmt, INTERRUPTED, "interrupted")
    clean = [{k: v for k, v in item.items() if not k.startswith("_")} for item in verdicts]
    failed_shards, code = [v["label"] for v in clean if v["exit"]], worst([v["exit"] for v in clean])
    _write_cloud_junit(root, getattr(args, "junit", None), verdicts)
    if args.json_out:
        jp = Path(root) / args.json_out; jp.parent.mkdir(parents=True, exist_ok=True)
        jp.write_text(json.dumps({"exitCode": code, "version": version, "tasks": clean}, indent=1) + "\n", encoding="utf-8")
    if fmt == "json":
        summary = {"tasks": len(clean), "passed": len(clean) - len(failed_shards), "failed": len(failed_shards), **({"version": version} if version is not None else {})}
        print(agent.json_dumps_compact(agent.json_envelope("cloud", code, summary=summary, errors=[f"[{v['label']}] {v['verdict']}" for v in clean if v["exit"]], data={"version": version, "tasks": clean})), flush=True)
    elif fmt == "agent":
        lines = [f"{'FAIL' if code else 'OK'} cloud tasks={len(clean)} failed={len(failed_shards)}" + (f" version={version}" if version is not None else "")]
        for v in verdicts:
            if v["exit"]:
                lines.append(f"FAIL shard {v['label']}: {v['verdict']}")
                if (p := markers.parse(str(v.get("_output") or ""))).tests:
                    lines.extend(f"  {ln}" for ln in agent.format_run_agent(p, root=Path(root)).splitlines()[1:])
        print("\n".join(lines), flush=True)
    else:
        if shards and failed_shards: note(f"failed shards: {', '.join(failed_shards)}")
        if util.on_github_actions():
            for item in verdicts:
                util.annotate_test_failures(markers.parse(str(item.get("_output") or "")).tests, title=f"sert cloud ({item.get('label') or 'cloud'})", fallback_msg=str(item.get("verdict") or f"exit {item.get('exit')}") if item.get("exit") else None)
    return code
