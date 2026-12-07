"""`sert fetch` and `sert init`: verified release package + globalTypes download with `sert.lock`."""

from __future__ import annotations

import hashlib
import http.client
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import ssl
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile

from sert import VERSION, config as config_mod, lock as lock_mod, skill as skill_mod
from sert.util import OK, SertError, command, is_ci, note, posix, sert_alias_key, strip_jsonc, warn, write_atomic

DEFAULT_REPO, PARTS, _DRIVE_RE = "kohltastrophe/sert", ("sert", "types"), re.compile(r"^[A-Za-z]:")
_RELEASE_ASSETS_CACHE: dict[tuple[str, str, str], dict[str, str]] = {}
STARTER_TOML = '[sert]\nversion = "{version}"\n\n[test]\nspecs = ["test/**/*.spec.luau"]\n\n[coverage]\ninclude = ["src/**/*.luau"]\nmin = 80\n\n[lint]\npaths = ["src", "test"]\n'
STARTER_ROKIT = '[tools]\nluau = "luau-lang/luau@0.724"\nrojo = "rojo-rbx/rojo@7.7.0"\nselene = "Kampfkarren/selene@0.31.0"\nStyLua = "JohnnyMorganz/StyLua@2.5.2"\nluau-lsp = "JohnnyMorganz/luau-lsp@1.70.0"\n'
STARTER_SPEC = '--!strict\nlocal sert = require("@sert")\n\nsert.describe("starter", function()\n\tsert.test("adds integers", function()\n\t\tsert.eq(2 + 3, 5)\n\tend)\n\n\tsert.prop("addition commutes", function(g)\n\t\tlocal a, b = g:int(-100, 100), g:int(-100, 100)\n\t\tsert.eq(a + b, b + a)\n\tend)\nend)\n'
GITIGNORE_LINES = ("/.sert/", "/sert.local.toml", "/coverage.out")


def cache_dir() -> Path:
    if env := os.environ.get("SERT_CACHE"): return Path(env)
    if sys.platform == "win32": return Path(os.environ.get("LOCALAPPDATA") or (Path.home() / "AppData/Local")) / "sert"
    return (Path.home() / "Library/Caches/sert") if sys.platform == "darwin" else (Path(os.environ.get("XDG_CACHE_HOME") or (Path.home() / ".cache")) / "sert")


def release_url(repo: str, tag: str, asset: str) -> str:
    return f"{os.environ.get('SERT_GITHUB_URL', 'https://github.com').rstrip('/')}/{repo}/releases/download/{tag}/{asset}"


def types_url(lsp_version: str) -> str:
    return f"{os.environ.get('SERT_RAW_URL', 'https://raw.githubusercontent.com').rstrip('/')}/JohnnyMorganz/luau-lsp/{lsp_version}/scripts/globalTypes.d.luau"


class _DropAuthOnHostChange(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        r = super().redirect_request(req, fp, code, msg, headers, newurl)
        if r is not None and urllib.parse.urlparse(req.full_url).netloc != urllib.parse.urlparse(newurl).netloc:
            r.headers.pop("Authorization", None); r.unredirected_hdrs.pop("Authorization", None)
        return r


def _format_fetch_error(url: str, err: BaseException) -> str:
    if isinstance(err, urllib.error.HTTPError):
        hint = " (check [sert].version / [sert].repo, or set GITHUB_TOKEN for private repos or rate limits)" if err.code in (401, 403, 404) and "github" in url.lower() else ""
        return f"download failed ({url}): HTTP {err.code} {err.reason}{hint}"
    if isinstance(err, urllib.error.URLError):
        hint = " (check system CA certificates / SSL_CERT_FILE or corporate proxy settings)" if isinstance(err.reason, ssl.SSLError) else " (check network / HTTPS_PROXY, or pass --offline if cached)"
        return f"download failed ({url}): {err}{hint}"
    return f"download failed ({url}): {err!r}" if isinstance(err, http.client.IncompleteRead) else f"download failed ({url}): {err}"


def fetch_raw_bytes(url: str, *, repo: str | None = None, tag: str | None = None, asset: str | None = None) -> bytes:
    token, host, api_ov = os.environ.get("GITHUB_TOKEN", "").strip(), urllib.parse.urlparse(url).netloc.lower(), os.environ.get("SERT_GITHUB_API_URL", "").strip().rstrip("/")
    opener = urllib.request.build_opener(_DropAuthOnHostChange)
    if token and repo and tag and asset and (host == "github.com" or bool(api_ov)):
        base = api_ov or "https://api.github.com"
        if (key := (base, str(repo), str(tag))) not in _RELEASE_ASSETS_CACHE:
            meta_url = f"{base}/repos/{repo}/releases/tags/{tag}"
            try:
                with opener.open(urllib.request.Request(meta_url, headers={"User-Agent": f"sert/{VERSION}", "Accept": "application/vnd.github+json", "Authorization": f"Bearer {token}"}), timeout=60) as resp:
                    payload = json.loads(resp.read().decode("utf-8"))
            except urllib.error.HTTPError as err: raise SertError(f"GitHub release lookup failed ({meta_url}): HTTP {err.code} {err.reason}") from err
            except (OSError, ValueError, urllib.error.URLError) as err: raise SertError(f"GitHub release lookup failed ({meta_url}): {err}") from err
            _RELEASE_ASSETS_CACHE[key] = {str(i["name"]): str(i["url"]) for i in payload.get("assets", ()) if isinstance(i, dict) and i.get("name") and i.get("url")}
        if not (asset_url := _RELEASE_ASSETS_CACHE[key].get(str(asset))): raise SertError(f"asset {asset!r} not found in release {repo}@{tag}")
        req = urllib.request.Request(asset_url, headers={"User-Agent": f"sert/{VERSION}", "Accept": "application/octet-stream", "Authorization": f"Bearer {token}"})
    else:
        req = urllib.request.Request(url, headers={"User-Agent": f"sert/{VERSION}", **({"Authorization": f"Bearer {token}"} if token and host in ("github.com", "api.github.com") else {})})
    try:
        with opener.open(req, timeout=120) as resp:
            data = resp.read()
            if (cl := resp.headers.get("Content-Length") if getattr(resp, "headers", None) else None) and cl.isdigit() and len(data) < int(cl):
                raise SertError(_format_fetch_error(url, http.client.IncompleteRead(data, int(cl) - len(data))))
            return data
    except SertError: raise
    except (OSError, urllib.error.URLError, http.client.HTTPException) as err: raise SertError(_format_fetch_error(url, err)) from err


read_url = fetch_raw_bytes
offline = lambda: os.environ.get("SERT_OFFLINE", "").strip().lower() in ("1", "true", "yes")
download = lambda url, dest, *, offline=False, expected_sha256=None: download_verified(url, dest, offline=offline, expected_sha256=expected_sha256)[0]


def download_verified(url: str, dest: Path, *, offline: bool = False, expected_sha256: str | None = None, repo: str | None = None, tag: str | None = None, asset: str | None = None, mode: int | None = None) -> tuple[Path, str]:
    label = asset or dest.name
    if dest.is_file():
        actual = lock_mod.sha256_file(dest)
        if expected_sha256 is not None: lock_mod.verify_file(label, dest, expected_sha256)
        return dest, actual
    if offline: raise SertError(f"not in cache (--offline): {url} (run `sert fetch` online once to populate cache)")
    dest.parent.mkdir(parents=True, exist_ok=True); note(f"downloading {Path(urllib.parse.urlparse(url).path).name}")
    data = fetch_raw_bytes(url, repo=repo, tag=tag, asset=asset)
    actual = lock_mod.verify_bytes(label, data, expected_sha256) if expected_sha256 is not None else lock_mod.sha256_bytes(data)
    write_atomic(dest, data, mode=mode)
    return dest, actual


def cache_key(url: str) -> str:
    return f"{hashlib.sha256(url.encode('utf-8')).hexdigest()[:16]}-{Path(urllib.parse.urlparse(url).path).name or 'blob'}"


def _safe_rel(name: str, strip: int) -> Path | None:
    norm = name.replace("\\", "/")
    if norm.startswith("/") or _DRIVE_RE.match(norm): raise SertError(f"archive entry climbs out of destination: {name}")
    parts = [p for p in PurePosixPath(norm).parts if p not in ("", "/", ".")]
    if any(p == ".." or _DRIVE_RE.match(p) for p in parts): raise SertError(f"archive entry climbs out of destination: {name}")
    return Path(*parts[strip:]) if parts[strip:] else None


def extract_archive(archive: Path, dest: Path, strip: int = 0) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(dir=dest.parent, prefix=f".{dest.name}."))
    staging_res = staging.resolve()
    try:
        with zipfile.ZipFile(archive) as zf:
            for info in zf.infolist():
                if info.is_dir(): continue
                if (info.external_attr >> 16) & 0o170000 == 0o120000: raise SertError(f"refusing symlink in archive: {info.filename}")
                if (rel := _safe_rel(info.filename, strip)) is None: continue
                if not (out := (staging / rel).resolve()).is_relative_to(staging_res): raise SertError(f"archive entry climbs out of destination: {info.filename}")
                out.parent.mkdir(parents=True, exist_ok=True)
                with zf.open(info) as src, open(out, "wb") as dst: shutil.copyfileobj(src, dst)
        if dest.exists(): shutil.rmtree(dest)
        os.replace(staging, dest)
    except BaseException: shutil.rmtree(staging, ignore_errors=True); raise


def _mirror_tree(source: Path, dest: Path) -> None:
    if not source.is_dir(): raise SertError(f"source directory not found: {source}")
    dest.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(dir=dest.parent, prefix=f".{dest.name}."))
    try:
        shutil.rmtree(staging); shutil.copytree(source, staging, ignore=shutil.ignore_patterns(".git", ".sert", "__pycache__", "*.pyc"))
        if dest.exists(): shutil.rmtree(dest)
        os.replace(staging, dest)
    except BaseException: shutil.rmtree(staging, ignore_errors=True); raise


def _fetch_sert(cfg: config_mod.Config, existing_lock: dict | None, *, offline: bool) -> tuple[str | None, dict[str, dict[str, str]]]:
    dest = cfg.root / ".sert/sert"
    if "sert" in (overrides := cfg.overrides): warn(f"using [override].sert = {overrides['sert']}"); return str(overrides["sert"]), {}
    if env_src := os.environ.get("SERT_SOURCE"):
        sr = Path(env_src).resolve(); warn(f"mirroring sert from SERT_SOURCE={sr}"); dest.mkdir(parents=True, exist_ok=True); _mirror_tree(sr / "src", dest / "src")
        for ex in ("default.project.json", "LICENSE.txt"):
            if (sr / ex).is_file(): shutil.copy2(sr / ex, dest / ex)
        return str(dest), {}
    sert_tbl = cfg.table("sert")
    if not (version_raw := sert_tbl.get("version")): return None, {}
    ver, repo = str(version_raw).strip(), str(sert_tbl.get("repo") or DEFAULT_REPO).strip()
    tag, pyz_name, zip_name = f"v{ver}", f"sert-{ver}.pyz", f"sert-{ver}.zip"
    pyz_url, zip_url, sums_url = release_url(repo, tag, pyz_name), release_url(repo, tag, zip_name), release_url(repo, tag, "SHA256SUMS")
    locked = existing_lock.get("assets", {}) if (existing_lock and existing_lock.get("version") == ver) else {}
    l_pyz, l_zip = (locked.get("sert.pyz") or {}).get("sha256"), (locked.get("sert.zip") or {}).get("sha256")
    sums_cache, sums = cache_dir() / "cli" / f"sert-{ver}.SHA256SUMS", {}
    if sums_cache.is_file(): sums = lock_mod.parse_sha256sums(sums_cache.read_text(encoding="utf-8"), str(sums_cache))
    elif not offline:
        raw_sums = fetch_raw_bytes(sums_url, repo=repo, tag=tag, asset="SHA256SUMS")
        sums = lock_mod.parse_sha256sums(raw_sums.decode("utf-8", errors="replace"), sums_url); write_atomic(sums_cache, raw_sums)
    elif not (l_pyz and l_zip): raise SertError(f"cannot verify sert {ver} in --offline mode without sert.lock or cached SHA256SUMS")
    if sums:
        if pyz_name not in sums or zip_name not in sums: raise SertError(f"SHA256SUMS for {repo}@{tag} is missing {pyz_name} or {zip_name}")
        for nm, lk in ((pyz_name, l_pyz), (zip_name, l_zip)):
            if lk and lk != sums[nm]: raise SertError(f"SHA-256 mismatch for {nm}: sert.lock has {lk}, SHA256SUMS has {sums[nm]}")
    _, pyz_sha = download_verified(pyz_url, cache_dir() / "cli" / pyz_name, offline=offline, expected_sha256=l_pyz or sums[pyz_name], repo=repo, tag=tag, asset=pyz_name, mode=0o755)
    archive, zip_sha = download_verified(zip_url, cache_dir() / "downloads" / cache_key(zip_url), offline=offline, expected_sha256=l_zip or sums[zip_name], repo=repo, tag=tag, asset=zip_name)
    stamp, marker = f"{zip_url}#{zip_sha}", dest.parent / f".{dest.name}.stamp"
    if not (dest.exists() and marker.is_file() and marker.read_text(encoding="utf-8").strip() == stamp):
        extract_archive(archive, dest, strip=0); marker.write_text(stamp + "\n", encoding="utf-8")
    return str(dest), {"sert.pyz": {"name": pyz_name, "url": pyz_url, "sha256": pyz_sha}, "sert.zip": {"name": zip_name, "url": zip_url, "sha256": zip_sha}}


def _fetch_types(cfg: config_mod.Config, existing_lock: dict | None, *, offline: bool) -> tuple[str, dict[str, dict[str, str]]]:
    lsp_ver, asset = lock_mod.read_rokit_lsp_version(cfg.root), "globalTypes.d.luau"
    url, locked = types_url(lsp_ver), ((existing_lock or {}).get("assets") or {}).get(asset)
    exp = locked.get("sha256") if isinstance(locked, dict) and locked.get("lsp_version") in (None, lsp_ver) else None
    cached, sha = download_verified(url, cache_dir() / "downloads" / cache_key(url), offline=offline, expected_sha256=exp, asset=asset)
    dest = cfg.root / ".sert/types" / asset
    if not (dest.is_file() and lock_mod.sha256_file(dest) == sha): write_atomic(dest, cached.read_bytes())
    return str(dest), {asset: {"name": asset, "url": url, "sha256": sha, "lsp_version": lsp_ver}}


def insert_alias_preserving_jsonc(raw: str, alias_key: str, alias_value: str) -> str | None:
    tok_re, pos = re.compile(r'("(?:\\.|[^"\\])*")|//[^\r\n]*|/\*[\s\S]*?\*/|(\{)'), 0
    while m := tok_re.search(raw, pos):
        pos = m.end()
        if m.group(1) is None or json.loads(m.group(1)) != "aliases": continue
        if not (cb := re.match(r"^(?:\s|//[^\r\n]*|/\*[\s\S]*?\*/)*:(?:\s|//[^\r\n]*|/\*[\s\S]*?\*/)*\{", raw[pos:])): continue
        b_idx = pos + cb.end() - 1
        after, ej = raw[b_idx + 1 :], f"{json.dumps(alias_key)}: {json.dumps(alias_value)}"
        if ec := re.match(r"^(\s*)\}", after): return raw[: b_idx + 1] + f"\n    {ej}\n  " + raw[b_idx + 1 + len(ec.group(1)) :]
        ind = im.group(1) if (im := re.search(r'\n([ \t]+)"', after)) else "    "
        return raw[: b_idx + 1] + f"\n{ind}{ej}," + after
    return None


def _update_luaurc(root: Path, *, want_sert: bool) -> None:
    if not want_sert: return
    path, target, raw, data = root / ".luaurc", "./.sert/sert/src", "", {}
    if path.is_file():
        try: raw = path.read_text(encoding="utf-8-sig"); data = json.loads(strip_jsonc(raw))
        except (OSError, ValueError) as err: raise SertError(f"{path}: invalid JSON/JSONC ({err})") from err
        if not isinstance(data, dict): raise SertError(f"{path}: expected a JSON object")
    if not isinstance(aliases := data.setdefault("aliases", {}), dict): raise SertError(f"{path}: aliases must be a JSON object")
    if (key := sert_alias_key(aliases)) is not None:
        if aliases[key] != target: warn(f".luaurc already sets aliases.{key} = {aliases[key]!r}; leaving it alone")
        return
    if raw and ("//" in raw or "/*" in raw) and (pres := insert_alias_preserving_jsonc(raw, "sert", target)) is not None:
        json.loads(strip_jsonc(pres)); write_atomic(path, pres.encode("utf-8")); return
    aliases["sert"] = target; write_atomic(path, (json.dumps(data, indent=2) + "\n").encode("utf-8"))


def override_paths(cfg: config_mod.Config) -> dict[str, Path]:
    out = dict(cfg.overrides)
    if "sert" not in out and (env_src := os.environ.get("SERT_SOURCE")): out["sert"] = Path(env_src).resolve() / "src"
    return out


def sert_src(cfg: config_mod.Config) -> Path:
    if "sert" in (ov := override_paths(cfg)): return ov["sert"]
    return (cfg.root / "src") if (not cfg.table("sert").get("version") and (cfg.root / "src/init.luau").is_file()) else (cfg.root / ".sert/sert/src")


types_path = lambda root: Path(root) / ".sert/types/globalTypes.d.luau"


def ensure_types(cfg: config_mod.Config) -> Path:
    if not (p := types_path(cfg.root)).is_file(): _fetch_types(cfg, lock_mod.load_lock(cfg.root), offline=False)
    return p


def unpinned_sert(cfg: config_mod.Config) -> str | None:
    if ((cfg.root / "src/init.luau").is_file() and (cfg.root / "python/sert").is_dir()) or "sert" in override_paths(cfg) or cfg.table("sert").get("version"): return None
    return f'sert.toml has no [sert].version (add [sert] version = "{VERSION}" and run `{command("fetch")}`)'


def refresh_overrides(cfg: config_mod.Config) -> int:
    if (ov := cfg.overrides) and is_ci(): raise SertError("[override] cannot be active when CI=true")
    if "sert" in ov:
        sr, dest = ov["sert"], cfg.root / ".sert/sert"
        _mirror_tree(sr / "src" if (sr / "src").is_dir() else sr, dest / "src")
        for ex in ("default.project.json", "LICENSE.txt"):
            if (sr / ex).is_file(): shutil.copy2(sr / ex, dest / ex)
        return 1
    if (env_src := os.environ.get("SERT_SOURCE")) and (sr := Path(env_src).resolve()) != cfg.root.resolve() and (sr / "src").is_dir():
        _mirror_tree(sr / "src", cfg.root / ".sert/sert/src"); return 1
    return 0


def ensure_fetched(cfg: config_mod.Config) -> None:
    if cfg.overrides and is_ci(): raise SertError("[override] cannot be active when CI=true")
    if cfg.table("sert").get("version") and "sert" not in override_paths(cfg) and not (cfg.root / ".sert/sert/src").is_dir():
        if offline(): raise SertError(f"sert {cfg.table('sert').get('version')} is not fetched (run `{command('fetch')}`)")
        fetch(cfg, only={"sert"})


def _write_bin_wrapper(root: Path) -> Path:
    bin_dir = root / ".sert/bin"; bin_dir.mkdir(parents=True, exist_ok=True); posix_path = bin_dir / "sert"
    write_atomic(posix_path, ('#!/bin/sh\nROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"\nPY="${PYTHON:-}"\nif [ -z "$PY" ]; then\n  if command -v python3 >/dev/null 2>&1; then PY="python3"\n  elif command -v python >/dev/null 2>&1; then PY="python"\n  else echo "sert: python3 or python not found on PATH" >&2; exit 2; fi\nfi\nif [ -f "$ROOT/tools/sert.py" ]; then exec "$PY" "$ROOT/tools/sert.py" "$@"\nelif [ -f "$ROOT/.sert/sert.pyz" ]; then exec "$PY" "$ROOT/.sert/sert.pyz" "$@"\nelif [ -f "$ROOT/python/sert/__main__.py" ]; then PYTHONPATH="$ROOT/python${PYTHONPATH:+:$PYTHONPATH}" exec "$PY" -P -m sert "$@"\nfi\necho "sert: could not locate tools/sert.py or .sert/sert.pyz under $ROOT" >&2\nexit 2\n').encode("utf-8"), 0o755)
    write_atomic(bin_dir / "sert.cmd", ('@echo off\r\nsetlocal\r\nfor %%I in ("%~dp0..\\..") do set "ROOT=%%~fI"\r\nif not defined PYTHON (\r\n  where python >nul 2>nul && (set "PY=python") || (set "PY=python3")\r\n) else (\r\n  set "PY=%PYTHON%"\r\n)\r\nif exist "%ROOT%\\tools\\sert.py" goto :run_stub\r\nif exist "%ROOT%\\.sert\\sert.pyz" goto :run_pyz\r\nif exist "%ROOT%\\python\\sert\\__main__.py" goto :run_pkg\r\necho sert: could not locate tools\\sert.py or .sert\\sert.pyz under %ROOT% 1>&2\r\nexit /b 2\r\n:run_stub\r\n"%PY%" "%ROOT%\\tools\\sert.py" %*\r\nexit /b %ERRORLEVEL%\r\n:run_pyz\r\n"%PY%" "%ROOT%\\.sert\\sert.pyz" %*\r\nexit /b %ERRORLEVEL%\r\n:run_pkg\r\nset "PYTHONPATH=%ROOT%\\python;%PYTHONPATH%"\r\n"%PY%" -P -m sert %*\r\nexit /b %ERRORLEVEL%\r\n').encode("utf-8"), 0o644)
    return posix_path


def fetch(cfg: config_mod.Config, *, only: set[str] | None = None, offline: bool | None = None, update_luaurc: bool = True) -> dict:
    is_off, wanted = (globals()["offline"]() if offline is None else offline), (only or set(PARTS))
    if unknown := wanted - set(PARTS): raise SertError(f"--only: unknown category {', '.join(sorted(unknown))} (choose from {', '.join(PARTS)})")
    existing = lock_mod.load_lock(cfg.root)
    result, collected = {}, dict(existing.get("assets", {})) if existing else {}
    if "sert" in wanted:
        sp, sa = _fetch_sert(cfg, existing, offline=is_off)
        result["sert"], result["bin"] = sp, str(_write_bin_wrapper(cfg.root)); collected.update(sa)
        if update_luaurc: _update_luaurc(cfg.root, want_sert=bool(cfg.table("sert").get("version")) and "sert" not in cfg.overrides)
    if "types" in wanted:
        tp, ta = _fetch_types(cfg, existing, offline=is_off); result["types"] = tp; collected.update(ta)
    st = cfg.table("sert")
    if (ver := st.get("version")) and not is_off and "sert" not in cfg.overrides and not os.environ.get("SERT_SOURCE") and "sert.pyz" in collected and "sert.zip" in collected:
        result["lock"] = str(lock_mod.write_lock(cfg.root, str(ver).strip(), str(st.get("repo") or DEFAULT_REPO).strip(), collected))
    return result


def stub_bytes() -> bytes:
    here = Path(__file__).resolve()
    if (arc := here.parents[1]).is_file() and zipfile.is_zipfile(arc):
        with zipfile.ZipFile(arc) as zf:
            if "sert/_stub/sert.py" in zf.namelist(): return zf.read("sert/_stub/sert.py")
    for cand in (here.parent / "_stub/sert.py", here.parents[2] / "tools/sert.py"):
        if cand.is_file(): return cand.read_bytes()
    raise SertError("bundled tools/sert.py stub not found")


def init(root: Path, *, force: bool = False, do_fetch: bool = False, agents: bool = False) -> list[str]:
    root, written = root.resolve(), []
    root.mkdir(parents=True, exist_ok=True)
    for rel, body, mode in ((config_mod.CONFIG, STARTER_TOML.format(version=VERSION).encode(), None), ("rokit.toml", STARTER_ROKIT.encode(), None), ("tools/sert.py", stub_bytes(), 0o755)):
        p = root / rel
        if not p.exists() or force: p.parent.mkdir(parents=True, exist_ok=True); write_atomic(p, body, mode=mode); written.append(posix(p, root))
    gi = root / ".gitignore"
    ex_gi = gi.read_text(encoding="utf-8") if gi.is_file() else ""
    if missing := [ln for ln in GITIGNORE_LINES if ln not in {l.strip() for l in ex_gi.splitlines()}]:
        write_atomic(gi, (ex_gi + ("" if not ex_gi or ex_gi.endswith("\n") else "\n") + "\n".join(missing) + "\n").encode("utf-8")); written.append(".gitignore")
    if not (rc := root / ".luaurc").exists(): write_atomic(rc, (json.dumps({"aliases": {"sert": "./.sert/sert/src"}}, indent=2) + "\n").encode("utf-8")); written.append(".luaurc")
    else: _update_luaurc(root, want_sert=True)
    if not (any(root.glob("test/**/*.spec.luau")) or any(root.glob("tests/**/*.spec.luau"))) and (not (st := root / "test/example.spec.luau").exists() or force):
        st.parent.mkdir(parents=True, exist_ok=True); write_atomic(st, STARTER_SPEC.encode()); written.append(posix(st, root))
    if agents and (not (sp := root / skill_mod.SKILL_REL).exists() or force): skill_mod.install_skill(sp, force=True); written.append(posix(sp, root))
    if do_fetch: fetch(config_mod.load(root))
    return written


def cmd_fetch(args) -> int:
    result = fetch(config_mod.from_args(args), only=({item.strip() for raw in (args.only or []) for item in raw.split(",") if item.strip()} or None), offline=True if args.offline else None)
    if args.json: print(json.dumps(result, indent=2))
    else:
        for k in ("sert", "types", "lock"):
            if result.get(k): print(f"{k}: {result[k]}")
    return OK


def cmd_init(args) -> int:
    skill_arg, want_stdout, want_json = getattr(args, "skill", None), bool(getattr(args, "stdout", False)), bool(getattr(args, "json", False))
    if want_json and want_stdout: raise SertError("sert init: pass either --json or --stdout, not both")
    if skill_arg is not None and (want_json or want_stdout): raise SertError("sert init: pass either a target directory for --skill or --stdout/--json, not both")
    if (skill_arg is not None or want_stdout or want_json) and (bool(getattr(args, "fetch", False)) or bool(getattr(args, "agents", False))):
        raise SertError("sert init: --skill/--stdout/--json cannot be combined with --fetch or --agents")
    if want_json: sys.stdout.write(json.dumps(skill_mod.skill_schema(), indent=2) + "\n"); sys.stdout.flush(); return OK
    if want_stdout:
        md = skill_mod.render_skill_markdown(); sys.stdout.write(md if md.endswith("\n") else md + "\n"); sys.stdout.flush(); return OK
    if skill_arg is not None:
        base = Path(args.root).resolve() if getattr(args, "root", None) is not None else config_mod.find_root(None)
        dest = (base / skill_mod.SKILL_REL).parent if skill_arg == "" else (Path(skill_arg) if Path(skill_arg).is_absolute() else (base / skill_arg))
        ws = skill_mod.install_skill(dest, force=True)
        try: rel = posix(ws.resolve(), base.resolve())
        except ValueError: rel = str(ws)
        print(f"wrote {rel}"); return OK
    written = init(config_mod.find_root(args.root), force=args.force, do_fetch=args.fetch, agents=bool(getattr(args, "agents", False)))
    print("\n".join(f"wrote {r}" for r in written) if written else "nothing to write (pass --force to overwrite)")
    if not args.fetch: print(f"next: run `rokit install` and `{command('fetch')}`")
    return OK


def add_fetch_parser(subparsers, parents) -> None:
    p = subparsers.add_parser("fetch", parents=parents, help="Download and SHA-256 verify the sert package and Luau globalTypes")
    p.add_argument("--only", action="append", metavar="PART", help="Comma-separated subset of: sert, types")
    p.add_argument("--offline", action="store_true", help="Use cached downloads only")
    p.add_argument("--json", action="store_true", help="Print resolved paths as JSON")
    p.set_defaults(func=cmd_fetch)


def add_init_parser(subparsers, parents) -> None:
    p = subparsers.add_parser("init", parents=parents, help="Scaffold sert.toml, rokit.toml, tools/sert.py, .luaurc, .gitignore, starter spec, or AI skill")
    for flags, kw in (
        (("--force",), dict(action="store_true", help="Overwrite existing files")),
        (("--fetch",), dict(action="store_true", help="Run `sert fetch` right after writing")),
        (("--agents",), dict(action="store_true", help="Write .agents/skills/sert/SKILL.md")),
        (("--skill",), dict(nargs="?", const="", default=None, metavar="DIR", help="Write AI agent SKILL.md into DIR")),
        (("--stdout",), dict(action="store_true", help="Print AI agent SKILL.md to stdout")),
        (("--json",), dict(action="store_true", help="Print machine-readable CLI schema as JSON")),
    ):
        p.add_argument(*flags, **kw)
    p.set_defaults(func=cmd_init)
