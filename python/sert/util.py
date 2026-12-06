"""Shared CLI helpers: exit codes, errors, JSONC parsing, Rokit lookup, locking, and path utilities."""

from __future__ import annotations

from contextlib import contextmanager, suppress
import errno
import inspect
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

OK, FAILED, INFRA, TIMEOUT, INTERRUPTED = 0, 1, 2, 3, 130
GLOB_CHARS = frozenset("*?[")
_JSONC_COMMENT_OR_STRING = re.compile(r'("(?:\\.|[^"\\])*")|//[^\r\n]*|/\*[\s\S]*?\*/')
_JSONC_TRAILING_COMMA = re.compile(r'("(?:\\.|[^"\\])*")|,(\s*[}\]])')
_LUAU_ESCAPES = {"\\": "\\\\", '"': '\\"', "\n": "\\n", "\r": "\\r", "\t": "\\t"}


class SertError(Exception):
    def __init__(self, message: str, code: int = INFRA):
        super().__init__(message)
        self.code = code


def warn(message: str, *, err=None) -> None:
    print(f"warning: {message}", file=sys.stderr if err is None else err, flush=True)


def note(message: str, *, err=None) -> None:
    print(message, file=sys.stderr if err is None else err, flush=True)


def is_ci() -> bool:
    return os.environ.get("CI", "").strip().lower() in ("1", "true", "yes")


def command(rest: str) -> str:
    return f"{os.environ.get('SERT_PYTHON') or 'python3'} tools/sert.py {rest}" if os.environ.get("SERT_ROOT") else f"sert {rest}"


def strip_jsonc(text: str) -> str:
    if text.startswith("\ufeff"):
        text = text[1:]
    cleaned = _JSONC_COMMENT_OR_STRING.sub(lambda m: m.group(1) if m.group(1) is not None else ("\n" * nl if (nl := m.group(0).count("\n")) else " "), text)
    return _JSONC_TRAILING_COMMA.sub(lambda m: m.group(1) if m.group(1) is not None else m.group(2), cleaned)


strip_trailing_commas = strip_jsonc


def load_json(path: str | Path):
    try:
        with open(path, encoding="utf-8-sig") as handle:
            return json.loads(strip_jsonc(handle.read()))
    except (OSError, ValueError):
        return None


def load_json_strict(path: str | Path):
    target = Path(path)
    if not target.is_file():
        return None
    try:
        with open(target, encoding="utf-8-sig") as handle:
            return json.loads(strip_jsonc(handle.read()))
    except (OSError, UnicodeDecodeError, ValueError) as err:
        raise SertError(f"{target}: invalid JSON/JSONC: {err}") from err


def sert_alias_key(aliases: dict) -> str | None:
    return next((k for k in aliases if isinstance(k, str) and k.lower() == "sert"), None)


def sert_alias(root: Path):
    data = load_json(root / ".luaurc")
    aliases = data.get("aliases") if isinstance(data, dict) else None
    key = sert_alias_key(aliases) if isinstance(aliases, dict) else None
    return None if key is None else aliases[key]


def luau_string(text: str) -> str:
    out = ['"']
    for ch in text:
        code = ord(ch)
        if ch in _LUAU_ESCAPES:
            out.append(_LUAU_ESCAPES[ch])
        elif code < 0x20 or code == 0x7F:
            out.append(f"\\{code:03d}")
        elif code < 0x80:
            out.append(ch)
        else:
            out.append(f"\\u{{{0xFFFD if 0xD800 <= code <= 0xDFFF else code:X}}}")
    out.append('"')
    return "".join(out)


def _existing_dirs(raw_paths: list[str]) -> list[str]:
    return list(dict.fromkeys(e for r in raw_paths if os.path.isdir(e := os.path.expanduser(r))))


def rokit_bin_dirs() -> list[str]:
    return _existing_dirs([*([] if not (r := os.environ.get("ROKIT_ROOT")) else [os.path.join(r, "bin")]), os.path.join("~", ".rokit", "bin")])


def tool_bin_dirs() -> list[str]:
    return _existing_dirs([
        *rokit_bin_dirs(),
        *([os.path.join(v, "bin")] if (v := os.environ.get("AFTMAN_HOME")) else []),
        os.path.join("~", ".aftman", "bin"),
        *([os.path.join(v, "shims")] if (v := os.environ.get("MISE_DATA_DIR")) else []),
        *([os.path.join(v, "mise", "shims")] if (v := os.environ.get("XDG_DATA_HOME")) else []),
        os.path.join("~", ".local", "share", "mise", "shims"),
    ])


def tool_search_path() -> str:
    return os.pathsep.join(p for p in [os.environ.get("PATH", ""), *tool_bin_dirs()] if p)


def which(name: str, root: Path | None = None) -> str | None:
    if root is not None:
        names = (f"{name}.exe", f"{name}.cmd", f"{name}.bat") if os.name == "nt" else (name, f"{name}.exe")
        for cname in names:
            if (cand := root / ".sert" / "bin" / cname).is_file() and os.access(cand, os.X_OK):
                return str(cand)
    sp = tool_search_path() or None
    return shutil.which(name, path=sp) or (shutil.which("StyLua", path=sp) if name == "stylua" else None)


def need(name: str, root: Path | None = None) -> str:
    if found := which(name, root):
        return found
    raise SertError(f"{name} not found on PATH, ~/.rokit/bin, ~/.aftman/bin, or mise shims (run `rokit install` to install tools from rokit.toml)")


def git(root: Path, *args: str, env: dict | None = None, check: bool = True, input: str | None = None) -> str:
    result = subprocess.run(["git", "-C", str(root), *args], capture_output=True, encoding="utf-8", errors="replace", env=env, input=input, timeout=120)
    if check and result.returncode != 0:
        raise SertError(f"git {' '.join(args)} failed: {result.stderr.strip()}")
    return result.stdout.rstrip("\n")


def posix(path: Path, root: Path) -> str:
    try:
        return path.resolve().relative_to(root.resolve()).as_posix()
    except ValueError:
        return path.as_posix()


def write_atomic(path: Path, data: bytes, mode: int | None = None) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    handle = tempfile.NamedTemporaryFile(dir=path.parent, prefix=f".{path.name}.", delete=False)
    try:
        with handle:
            handle.write(data)
        if mode is not None:
            os.chmod(handle.name, mode)
        os.replace(handle.name, path)
    except BaseException:
        with suppress(OSError):
            os.unlink(handle.name)
        raise


@contextmanager
def file_lock(path: Path, *, wait_msg: str | None = None):
    """Advisory cross-process lock using `fcntl.flock` on POSIX (no-op fallback if unsupported)."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(str(path), os.O_CREAT | os.O_RDWR, 0o600)
    locked = False
    try:
        with suppress(ImportError, OSError):
            import fcntl
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                if wait_msg:
                    note(wait_msg)
                fcntl.flock(fd, fcntl.LOCK_EX)
            locked = True
        yield
    finally:
        if locked:
            with suppress(ImportError, OSError):
                import fcntl
                fcntl.flock(fd, fcntl.LOCK_UN)
        with suppress(OSError):
            os.close(fd)


def add_format_args(parser, *, agent_help: str = "token-minimal output for AI agents") -> None:
    parser.add_argument("--agent", action="store_true", help=agent_help)
    parser.add_argument("--format", choices=("human", "agent", "json"), default=None, help="output format (default: human; or agent when SERT_AGENT=1)")


def as_list(value) -> list:
    return [] if value is None else (list(value) if isinstance(value, (list, tuple)) else [value])


def check_selection(opts) -> None:
    for flag, least in (("runs", 1), ("replay", 0)):
        if (value := getattr(opts, flag, None)) is not None and value < least:
            raise SertError(f"--{flag} takes a whole number from {least}, got {value}")
    if (budget := getattr(opts, "budget", None)) is not None and not 0 < budget < math.inf:
        raise SertError(f"--budget takes a number of seconds above 0, got {budget:g}")


def interrupt(signum, frame):
    raise KeyboardInterrupt


class OutputClosed(KeyboardInterrupt):
    pass


class Guarded:
    def __init__(self, stream):
        self.stream, self._silenced = stream, False

    def write(self, text: str):
        try:
            return self._guard(self.stream.write, text)
        except UnicodeEncodeError:
            enc = getattr(self.stream, "encoding", None) or "utf-8"
            return self._guard(self.stream.write, text.encode(enc, errors="replace").decode(enc, errors="replace"))

    def flush(self) -> None:
        self._guard(self.stream.flush)

    def _guard(self, call, *args):
        try:
            return call(*args)
        except OSError as err:
            if not isinstance(err, BrokenPipeError) and not (os.name == "nt" and err.errno == errno.EINVAL):
                raise
            if self._silenced:
                return None
            self._silenced = True
            raise OutputClosed from None


def guarded(stream):
    return stream if isinstance(stream, Guarded) else Guarded(stream)


def worst(codes) -> int:
    codes = list(codes)
    for code in (INTERRUPTED, INFRA, TIMEOUT, FAILED):
        if code in codes:
            return code
    return INFRA if any(c < 0 for c in codes) else max(codes or [OK])


def build_place(root, project: str | Path, output: str | Path, *, quiet: bool = False) -> float | None:
    proj_path = Path(project) if Path(project).is_absolute() else (Path(root) / project)
    if not proj_path.is_file():
        note(f"Rojo project not found: {project} (create default.project.json or set [studio].project / [cloud].project in sert.toml)")
        return None
    if not quiet:
        print(f"rojo build {project} -> {output}", flush=True)
    started = time.monotonic()
    try:
        built = subprocess.run(
            [need("rojo", Path(root)), "build", str(project), "--output", str(output)],
            cwd=str(root), env=dict(os.environ, PATH=tool_search_path()),
            capture_output=quiet, encoding="utf-8" if quiet else None, errors="replace" if quiet else None, timeout=300,
        )
    except (SertError, OSError, subprocess.TimeoutExpired) as err:
        note(f"cannot run rojo: {err}")
        return None
    if built.returncode != 0:
        if quiet:
            sys.stderr.write((built.stdout or "") + (built.stderr or ""))
        note(f"rojo build {project} failed (exit {built.returncode})")
        return None
    return time.monotonic() - started


def has_glob(pattern: str) -> bool:
    return bool(GLOB_CHARS & set(pattern))


def expand_globs(root: Path, patterns, files: bool = False, missing: list | None = None) -> list[Path]:
    found: dict[str, Path] = {}
    for pattern in map(str, as_list(patterns)):
        pat = pattern.replace("\\", "/")
        matches = list(root.glob(pat.rstrip("/"))) if has_glob(pat) else ([t] if (t := root / pat).exists() else [])
        if files:
            matches = [p for p in matches if p.is_file()]
        if not matches and missing is not None:
            missing.append(pat)
        for p in matches:
            found.setdefault(posix(p, root), p)
    return [found[k] for k in sorted(found)]


def on_github_actions() -> bool:
    return os.environ.get("GITHUB_ACTIONS", "").strip().lower() == "true"


def annotate(kind: str, message: str, file: str | None = None, line: int | None = None, title: str | None = None, *, out=None) -> bool:
    if not on_github_actions():
        return False
    esc = lambda s: s.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
    esc_prop = lambda s: esc(s).replace(":", "%3A").replace(",", "%2C")
    props = ([f"file={esc_prop(str(file).replace(chr(92), '/'))}", *([f"line={int(line)}"] if line else [])] if file else []) + ([f"title={esc_prop(title)}"] if title else [])
    print(f"::{kind}{' ' + ','.join(props) if props else ''}::{esc(message)}", file=sys.stdout if out is None else out, flush=True)
    return True


def step_summary(markdown: str) -> bool:
    if not (path := os.environ.get("GITHUB_STEP_SUMMARY")):
        return False
    try:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(markdown if markdown.endswith("\n") else markdown + "\n")
    except OSError as err:
        warn(f"cannot write the step summary {path}: {err}")
        return False
    return True


def accepts_kwarg(fn, name: str) -> bool:
    target, seen = fn, set()
    while id(target) not in seen:
        seen.add(id(target))
        if callable(side := getattr(target, "side_effect", None)):
            target = side
        else:
            break
    try:
        return any(p.kind == inspect.Parameter.VAR_KEYWORD or p.name == name for p in inspect.signature(target).parameters.values())
    except (TypeError, ValueError):
        return False


def supported_kwargs(fn, **candidates) -> dict:
    return {k: v for k, v in candidates.items() if v is not None and accepts_kwarg(fn, k)}


def annotate_test_failures(tests: list[dict], *, title: str, fallback_msg: str | None = None, resolve_loc=None, out=None) -> None:
    if not on_github_actions():
        return
    failed = [t for t in tests if t.get("status") == "fail"]
    for t in failed:
        lf, ll = resolve_loc(t) if resolve_loc is not None else (t.get("file") or None, t.get("line") or None)
        annotate("error", f"{t.get('name', '?')}: {t.get('message') or 'failed'}", file=lf, line=ll, title=title, out=out)
    if fallback_msg and not failed:
        annotate("error", fallback_msg, title=title, out=out)
