"""Hybrid static + dynamic Test Impact Analysis (TIA), unified Rojo tree parser, and spec-routing dependency graph."""

from __future__ import annotations

from contextlib import suppress
from dataclasses import dataclass, field
import hashlib
import json
import os
from pathlib import Path
import sys

from sert import config as config_mod, coverage as coverage_mod, ouro_ast
from sert.util import SertError, as_list, expand_globs, load_json, load_json_strict, posix, strip_jsonc, write_atomic

COVERAGE_MAP_REL, GRAPH_CACHE_REL, _GRAPH_CACHE_VERSION = ".sert/coverage-map.json", ".sert/graph-cache.json", 1
DEFAULT_SPEC_GLOBS = ("test/**/*.spec.luau", "tests/**/*.spec.luau")
INIT_CLASS_MAP = (("init.luau", "ModuleScript"), ("init.lua", "ModuleScript"), ("init.server.luau", "Script"), ("init.server.lua", "Script"), ("init.client.luau", "LocalScript"), ("init.client.lua", "LocalScript"))
INIT_NAMES = tuple(n for n, _ in INIT_CLASS_MAP)
INIT_NAME_SET = frozenset(INIT_NAMES)
SCRIPT_CLASS_SUFFIXES = ((".server.luau", "Script"), (".server.lua", "Script"), (".client.luau", "LocalScript"), (".client.lua", "LocalScript"), (".luau", "ModuleScript"), (".lua", "ModuleScript"))
GLOBAL_INVALIDATION_NAMES = frozenset({"sert.toml", "sert.local.toml", ".luaurc", "rokit.toml", ".config.luau", "init.config.luau", ".sert-regressions.toml"})
_SKIP_DIRS, _CONTAINER_SHORT_NAMES = frozenset({".git", ".sert", "node_modules", "__pycache__", ".venv", "venv", "dist", "build"}), ("ReplicatedStorage", "ServerScriptService", "ServerStorage")


def _cfg_get(cfg, dotted: str, default=None):
    if isinstance(cfg, config_mod.Config): return cfg.get(dotted, default)
    if not isinstance(cfg, dict): return default
    if dotted in cfg: return cfg[dotted]
    node = cfg
    for part in dotted.split("."):
        if not isinstance(node, dict) or part not in node: return default
        node = node[part]
    return node


def _norm_rel(path: Path | str, root: Path) -> str:
    return coverage_mod.norm(str(path), root).lstrip("./") if str(path).startswith("./") else coverage_mod.norm(str(path), root)


def _is_inside_root(candidate: Path, root_res: Path) -> bool:
    try: r = candidate.resolve(); return r == root_res or r.is_relative_to(root_res)
    except OSError: return False


def _rel_if_inside(candidate: Path, root_res: Path) -> str | None:
    try:
        r = candidate.resolve()
        if not r.is_relative_to(root_res): return None
        rel = r.relative_to(root_res).as_posix()
        return None if (rel == ".sert" or rel.startswith(".sert/")) else rel
    except OSError: return None


def _resolve_module_path(base: Path, root_res: Path) -> str | None:
    cands = [base] if base.suffix in (".luau", ".lua") else [Path(f"{base}.luau"), Path(f"{base}.lua"), *(base / n for n in INIT_NAMES), base]
    return next((rel for c in cands if c.is_file() and c.suffix in (".luau", ".lua") and (rel := _rel_if_inside(c, root_res))), None)


def _load_luaurc_layers(rc_path: Path, visited: set[Path]) -> list[tuple[Path, dict[str, str]]]:
    res = rc_path.resolve()
    if res in visited or not res.is_file(): return []
    visited.add(res)
    if not isinstance(parsed := load_json_strict(res), dict): return []
    layers: list[tuple[Path, dict[str, str]]] = []
    if isinstance(ext := parsed.get("extends"), str) and ext.strip():
        ec = Path(ext.strip())
        ec = ec if ec.is_absolute() else (res.parent / ec)
        if (erc := ec if (ec.suffix == ".luaurc" or ec.name == ".luaurc" or ec.is_file()) else (ec / ".luaurc")).is_file():
            layers.extend(_load_luaurc_layers(erc, visited))
    if isinstance(aliases := parsed.get("aliases"), dict) and (clean := {k: v.replace("\\", "/") for k, v in aliases.items() if isinstance(k, str) and isinstance(v, str)}):
        layers.append((res.parent, clean))
    return layers


def load_luaurc_aliases(root: Path, directory: Path | None = None) -> dict[str, Path]:
    root_res = Path(root).resolve()
    cur = root_res if directory is None else Path(directory).resolve()
    if not cur.is_relative_to(root_res): cur = root_res
    chain: list[Path] = []
    while True:
        chain.append(cur)
        if cur == root_res or cur.parent == cur: break
        cur = cur.parent
    raw_aliases, lower_to_key, visited_rcs, resolved = {}, {}, set(), {}
    for folder in reversed(chain):
        for base_dir, aliases in _load_luaurc_layers(folder / ".luaurc", visited_rcs):
            for key, val in aliases.items():
                if (prev := lower_to_key.get(key.lower())) is not None and prev != key: raw_aliases.pop(prev, None)
                lower_to_key[key.lower()] = key; raw_aliases[key] = (base_dir, val)

    def resolve_alias(name: str, seen: set[str]) -> Path | None:
        if (canon := lower_to_key.get(name.lower())) is None or canon in seen: return None
        if canon in resolved: return resolved[canon]
        base_dir, target_str = raw_aliases[canon]
        if target_str.startswith("@"):
            head, _, tail = target_str[1:].partition("/")
            if (pt := resolve_alias(head, seen | {canon})) is None: return None
            out = (pt / tail).resolve() if tail else pt
        else:
            cand = Path(target_str)
            out = cand.resolve() if cand.is_absolute() else (base_dir / cand).resolve()
        resolved[canon] = out
        return out

    for key in list(raw_aliases): resolve_alias(key, set())
    return resolved


@dataclass(eq=False)
class _RojoNode:
    name: str; file: str | None = None; abs_file: Path | None = None; class_name: str = "Folder"
    children: dict[str, _RojoNode] = field(default_factory=dict); parent: _RojoNode | None = field(default=None, repr=False)
    value: str | None = None; props: dict | None = None; attributes: dict | None = None


RojoNode = _RojoNode


@dataclass
class RojoIndex:
    paths: dict[tuple[str, ...], str] = field(default_factory=dict)
    file_nodes: dict[str, list[_RojoNode]] = field(default_factory=dict)
    def resolve_path(self, parts: list[str] | tuple[str, ...]) -> str | None: return self.paths.get(tuple(p for p in parts if p))

    def resolve_script_relative(self, from_rel: str, parts: list[str] | tuple[str, ...]) -> str | None:
        for start in self.file_nodes.get(from_rel, ()):
            cur: _RojoNode | None = start
            for step in parts:
                if cur is None: break
                cur = cur.parent if step == "Parent" else cur.children.get(step)
            if cur is not None and cur.file is not None: return cur.file
        return None


def classify_script_file(name: str) -> tuple[str, str] | None:
    return next(((name[: -len(s)], cls) for s, cls in SCRIPT_CLASS_SUFFIXES if name.endswith(s)), None)


def classify_script_name(name: str) -> str | None:
    return hit[0] if (hit := classify_script_file(name)) else None


_classify_script_name = classify_script_name


def _apply_node_meta(node: _RojoNode, meta: dict, explicit_class: str | None = None) -> None:
    if isinstance(meta.get("className"), str) and not explicit_class: node.class_name = meta["className"]
    for src_keys, attr in ((("properties", "$properties"), "props"), (("attributes", "$attributes"), "attributes")):
        if isinstance(val := meta.get(src_keys[0]) or meta.get(src_keys[1]), dict) and val:
            setattr(node, attr, {**(getattr(node, attr) or {}), **val})


def _merge_rojo_nodes(target: _RojoNode, override: _RojoNode) -> None:
    if override.file is not None or override.abs_file is not None: target.file, target.abs_file, target.class_name = override.file, override.abs_file, override.class_name
    elif override.class_name != "Folder": target.class_name = override.class_name
    if override.value is not None: target.value = override.value
    for attr in ("props", "attributes"):
        if (ov := getattr(override, attr)) is not None: setattr(target, attr, {**(getattr(target, attr) or {}), **ov})
    for cname, cnode in override.children.items():
        if cname in target.children: _merge_rojo_nodes(target.children[cname], cnode)
        else: cnode.parent = target; target.children[cname] = cnode


def parse_rojo_project_tree(proj_file: Path, root_res: Path, *, include_meta: bool = False, include_txt: bool = False, strict_errors: bool = False, error_prefix: str = "[test].stage") -> _RojoNode | None:
    """Single source-of-truth Rojo `*.project.json` tree walker with cycle guards & dir/file merge."""
    active_projects, active_dirs = set(), set()
    load_meta = lambda p: d if (include_meta and p.is_file() and isinstance(d := load_json(p), dict)) else None

    def attach(parent: _RojoNode, child_name: str, child: _RojoNode) -> None:
        if child_name in parent.children: _merge_rojo_nodes(parent.children[child_name], child)
        else: child.parent = parent; parent.children[child_name] = child

    def walk_fs(fs_path: Path, name: str, explicit_class: str | None = None) -> _RojoNode | None:
        if not fs_path.exists(): return None
        if fs_path.is_file():
            if fs_path.name.endswith(".project.json"): return parse_project(fs_path, override_name=name)
            if include_txt and fs_path.name.endswith(".txt"):
                node = _RojoNode(name=name, class_name=explicit_class or "StringValue", value=fs_path.read_text(encoding="utf-8", errors="replace").rstrip("\r\n"))
                if m := load_meta(fs_path.parent / f"{fs_path.name[:-4]}.meta.json"): _apply_node_meta(node, m, explicit_class)
                return node
            if not (cl := classify_script_file(fs_path.name)): return None
            node = _RojoNode(name=name, file=_rel_if_inside(fs_path, root_res), abs_file=fs_path.resolve(), class_name=explicit_class or cl[1])
            if m := load_meta(fs_path.parent / f"{cl[0]}.meta.json"): _apply_node_meta(node, m, explicit_class)
            return node
        if (dir_res := fs_path.resolve()) in active_dirs: return None
        if (nested := (dir_res / "default.project.json").resolve()).is_file() and nested not in active_projects: return parse_project(nested, override_name=name)
        active_dirs.add(dir_res)
        try:
            node = _RojoNode(name=name, class_name=explicit_class or "Folder")
            for iname, icls in INIT_CLASS_MAP:
                if (cand := fs_path / iname).is_file():
                    node.file, node.abs_file, node.class_name = _rel_if_inside(cand, root_res), cand.resolve(), explicit_class or icls; break
            try: entries = sorted(fs_path.iterdir(), key=lambda p: p.name)
            except OSError: entries = []
            for ent in entries:
                if ent.name.startswith(".") or ent.name in INIT_NAME_SET or ent.name.endswith(".meta.json"): continue
                if ent.is_dir():
                    if (ch := walk_fs(ent, ent.name)) is not None:
                        if m := load_meta(fs_path / f"{ent.name}.meta.json"): _apply_node_meta(ch, m)
                        attach(node, ent.name, ch)
                elif ent.is_file() and not ent.name.endswith(".project.json"):
                    if (cname := (ent.name[:-4] if (include_txt and ent.name.endswith(".txt")) else classify_script_name(ent.name))) is not None and (ch := walk_fs(ent, cname)) is not None:
                        attach(node, cname, ch)
            if im := load_meta(fs_path / "init.meta.json"): _apply_node_meta(node, im, explicit_class)
            return node
        finally:
            active_dirs.discard(dir_res)

    def parse_tree_obj(tree: dict, base_dir: Path, name: str) -> _RojoNode:
        ec = tree.get("$className") if isinstance(tree.get("$className"), str) else None
        node = w if (isinstance(ps := tree.get("$path"), str) and (w := walk_fs((base_dir / ps).resolve(), name, explicit_class=ec)) is not None) else _RojoNode(name=name, class_name=ec or "Folder")
        if include_meta: _apply_node_meta(node, tree, ec)
        for k, v in sorted(tree.items()):
            if not k.startswith("$") and isinstance(v, dict): attach(node, k, parse_tree_obj(v, base_dir, k))
        return node

    def parse_project(path: Path, override_name: str | None = None) -> _RojoNode | None:
        if (res := path.resolve()) in active_projects: return None
        active_projects.add(res)
        try:
            if strict_errors:
                try: data = json.loads(strip_jsonc(res.read_text(encoding="utf-8-sig")))
                except (OSError, UnicodeDecodeError, json.JSONDecodeError) as err: raise SertError(f"{error_prefix}: {path}: {err}") from err
                if not isinstance(data, dict) or not isinstance(data.get("tree", {}), dict): raise SertError(f"{error_prefix}: {path}: must be a JSON object with a table tree")
                return parse_tree_obj(data.get("tree", {}), res.parent, override_name or str(data.get("name") or res.stem))
            data = load_json_strict(res)
            if not isinstance(data, dict) or not isinstance(data.get("tree"), dict): return None
            return parse_tree_obj(data["tree"], res.parent, override_name or (str(data["name"]) if isinstance(data.get("name"), str) else res.stem))
        finally:
            active_projects.discard(res)

    return parse_project(proj_file)


_parse_rojo_project_tree = parse_rojo_project_tree


def _index_rojo_tree(root_node: _RojoNode, index: RojoIndex) -> None:
    def record(node: _RojoNode, prefix: tuple[str, ...]) -> None:
        if node.file is not None:
            if prefix: index.paths.setdefault(prefix, node.file)
            if node not in (nodes := index.file_nodes.setdefault(node.file, [])): nodes.append(node)
        for cn, cnode in node.children.items(): record(cnode, (*prefix, cn))

    if root_node.class_name == "DataModel":
        for sn, snode in root_node.children.items(): record(snode, (sn,))
        taken = set(root_node.children)
        for cname in _CONTAINER_SHORT_NAMES:
            if container := root_node.children.get(cname):
                for short_n, short_node in container.children.items():
                    if short_n not in taken: taken.add(short_n); record(short_node, (short_n,))
    else:
        record(root_node, (root_node.name,))
        for cn, cnode in root_node.children.items(): record(cnode, (cn,))


def load_rojo_trees(root: Path, cfg=None) -> RojoIndex:
    root_res = Path(root).resolve()
    cands = ["default.project.json", "test/roblox/default.project.json", "test/default.project.json", *(val.strip() for key in ("test.stage", "studio.project", "lint.project") if isinstance(val := _cfg_get(cfg, key), str) and val.strip())]
    index, seen = RojoIndex(), set()
    for rel in cands:
        with suppress(OSError):
            if (res := (Path(rel) if os.path.isabs(rel) else (root_res / rel)).resolve()) not in seen and res.is_file():
                seen.add(res)
                if (tree := parse_rojo_project_tree(res, root_res)) is not None: _index_rojo_tree(tree, index)
    return index


def extract_requires(source: str, *, ast_data: dict[str, object] | None = None) -> tuple[list[str], list[tuple[str, list[str]]]]:
    data = ast_data if ast_data is not None else ouro_ast.analyze_one(source)
    return ([str(r) for r in raw] if isinstance(raw := data.get("strRequires"), list) else []), [(str(e["root"]), [str(p) for p in e["segments"]]) for e in (data.get("chainRequires") or ()) if isinstance(e, dict) and isinstance(e.get("root"), str) and isinstance(e.get("segments"), list)]


@dataclass
class DependencyGraph:
    root: Path; forward: dict[str, set[str]] = field(default_factory=dict); reverse: dict[str, set[str]] = field(default_factory=dict); rojo: RojoIndex = field(default_factory=RojoIndex)

    def add_edge(self, src_rel: str, dst_rel: str) -> None:
        if src_rel and dst_rel and src_rel != dst_rel:
            self.forward.setdefault(src_rel, set()).add(dst_rel); self.reverse.setdefault(dst_rel, set()).add(src_rel)

    def _traverse(self, adj: dict[str, set[str]], rel_file: str, transitive: bool) -> set[str]:
        norm_file = _norm_rel(rel_file, self.root)
        if not transitive: return set(adj.get(norm_file, ()))
        visited, stack = set(), list(adj.get(norm_file, ()))
        while stack:
            if (cur := stack.pop()) not in visited: visited.add(cur); stack.extend(adj.get(cur, ()))
        return visited

    def dependents(self, rel_file: str, *, transitive: bool = True) -> set[str]: return self._traverse(self.reverse, rel_file, transitive)
    def dependencies(self, rel_file: str, *, transitive: bool = True) -> set[str]: return self._traverse(self.forward, rel_file, transitive)


def _resolve_string_require(from_file: Path, spec_str: str, root_res: Path, aliases: dict[str, Path], rojo: RojoIndex) -> str | None:
    if not (spec := spec_str.replace("\\", "/").strip()): return None
    if spec == "@self": return _rel_if_inside(from_file, root_res)
    if spec.startswith("@self/"):
        sub = spec[6:]
        base = from_file.parent if from_file.name in INIT_NAME_SET else from_file.with_suffix("")
        res = _resolve_module_path(Path(os.path.normpath(base / sub)), root_res)
        return res if (res is not None or from_file.name in INIT_NAME_SET) else _resolve_module_path(Path(os.path.normpath(from_file.parent / sub)), root_res)
    if spec.startswith("@game/"):
        parts = [p for p in spec[6:].split("/") if p]
        if hit := rojo.resolve_path(parts): return hit
        ga = next((v for k, v in aliases.items() if k.lower() == "game"), None)
        return _resolve_module_path(Path(os.path.normpath(ga / "/".join(parts))), root_res) if ga and _is_inside_root(ga, root_res) else None
    if spec.startswith("@"):
        name, _, sub = spec[1:].partition("/")
        target = aliases.get(name) or next((v for k, v in aliases.items() if k.lower() == name.lower()), None)
        return _resolve_module_path(Path(os.path.normpath(target / sub if sub else target)), root_res) if target else None
    if spec.startswith(("./", "../")) or spec in (".", ".."):
        anchor = from_file.parent if (from_file.name not in INIT_NAME_SET or from_file.parent == root_res) else from_file.parent.parent
        return _resolve_module_path(Path(os.path.normpath(anchor / spec)), root_res)
    return None


def _resolve_chain_require(from_file: Path, from_rel: str, chain: tuple[str, list[str]], root_res: Path, rojo: RojoIndex) -> str | None:
    root_kind, parts = chain
    if root_kind == "game": return rojo.resolve_path(parts)
    if root_kind != "script": return None
    if hit := rojo.resolve_script_relative(from_rel, parts): return hit
    is_init = from_file.name in INIT_NAME_SET
    cur = from_file.parent if is_init else from_file
    for idx, step in enumerate(parts):
        if step == "Parent": cur = cur.parent
        elif idx == 0 and not is_init: return None
        else: cur = cur / step
    return _resolve_module_path(cur, root_res) if _is_inside_root(cur, root_res) else None


def _iter_luau_files(root_res: Path) -> list[Path]:
    found: list[Path] = []
    for cur, dirs, files in os.walk(root_res):
        dirs[:] = sorted(d for d in dirs if d not in _SKIP_DIRS)
        cp = Path(cur)
        found.extend(p for name in sorted(files) if name.endswith((".luau", ".lua")) and (p := cp / name).is_file() and not p.is_symlink())
    return found


def build_graph(root: Path, cfg=None, files: list[Path] | None = None, *, use_cache: bool = True) -> DependencyGraph:
    root_res = Path(root).resolve()
    rojo = load_rojo_trees(root_res, cfg)
    graph, alias_cache = DependencyGraph(root=root_res, rojo=rojo), {}
    raw_cache = load_json(root_res / GRAPH_CACHE_REL) if use_cache else None
    files_cache = raw_cache["files"] if isinstance(raw_cache, dict) and raw_cache.get("version") == _GRAPH_CACHE_VERSION and isinstance(raw_cache.get("files"), dict) else {}
    dirty, seen_rels, resolved_reqs, pending, pending_srcs = False, set(), [], [], {}
    for fp in (_iter_luau_files(root_res) if files is None else [Path(f).resolve() for f in files]):
        if (rel := _rel_if_inside(fp, root_res)) is None: continue
        seen_rels.add(rel); graph.forward.setdefault(rel, set()); graph.reverse.setdefault(rel, set())
        st = None
        if use_cache:
            try: st = fp.stat()
            except OSError: continue
        cached = files_cache.get(rel) if use_cache else None
        if isinstance(cached, dict) and st is not None and cached.get("mtime_ns") == st.st_mtime_ns and cached.get("size") == st.st_size and isinstance(cached.get("str_reqs"), list) and isinstance(cached.get("chain_reqs"), list):
            chains = [(str(c[0]), [str(p) for p in c[1]]) for c in cached["chain_reqs"] if isinstance(c, (list, tuple)) and len(c) == 2 and isinstance(c[1], (list, tuple))]
            resolved_reqs.append((fp, rel, [str(r) for r in cached["str_reqs"]], chains))
        else:
            try: src = fp.read_text(encoding="utf-8", errors="replace")
            except OSError: continue
            pending.append((fp, rel, st, src)); pending_srcs[rel] = src
    if pending_srcs:
        ast_by_rel = ouro_ast.analyze_batch(pending_srcs)
        for fp, rel, st, src in pending:
            sreqs, creqs = extract_requires(src, ast_data=ast_by_rel[rel])
            if use_cache and st is not None:
                files_cache[rel], dirty = {"mtime_ns": st.st_mtime_ns, "size": st.st_size, "str_reqs": list(sreqs), "chain_reqs": [[rk, list(ps)] for rk, ps in creqs]}, True
            resolved_reqs.append((fp, rel, sreqs, creqs))
    for fp, rel, sreqs, creqs in resolved_reqs:
        if sreqs:
            aliases = alias_cache.setdefault(fp.parent, load_luaurc_aliases(root_res, fp.parent))
            for lit in sreqs:
                if dst := _resolve_string_require(fp, lit, root_res, aliases, rojo): graph.add_edge(rel, dst)
        for ch in creqs:
            if dst := _resolve_chain_require(fp, rel, ch, root_res, rojo): graph.add_edge(rel, dst)
    if use_cache and files is None and files_cache:
        for stale in [k for k in files_cache if k not in seen_rels]: files_cache.pop(stale, None); dirty = True
    if use_cache and dirty:
        with suppress(OSError): write_atomic(root_res / GRAPH_CACHE_REL, (json.dumps({"version": _GRAPH_CACHE_VERSION, "files": files_cache}, separators=(",", ":"), sort_keys=True) + "\n").encode("utf-8"))
    return graph


def load_coverage_map(root: Path) -> dict:
    return data if isinstance(data := load_json(Path(root) / COVERAGE_MAP_REL), dict) and data.get("version") == 1 and isinstance(data.get("specs"), dict) else {"version": 1, "specs": {}}


def save_coverage_map(root: Path, data: dict) -> Path:
    path = Path(root) / COVERAGE_MAP_REL
    write_atomic(path, (json.dumps(data, indent=2, sort_keys=True) + "\n").encode("utf-8"))
    return path


def _file_sha256(path: Path) -> str:
    try: return hashlib.sha256(path.read_bytes()).hexdigest()
    except OSError: return ""


def record_specs_coverage(root: Path, updates: list[tuple[str, dict, int, bool]]) -> dict:
    root_p, cov_map = Path(root), load_coverage_map(Path(root))
    for spec_rel, cov_files, ms, exact in updates:
        norm_spec, norm_files = _norm_rel(spec_rel, root_p), {}
        for src_name, raw_lines in cov_files.items():
            src_rel = _norm_rel(src_name, root_p)
            if not src_rel or src_rel.startswith(("/", "../")) or (len(src_rel) >= 2 and src_rel[1] == ":"): continue
            if hits := sorted({int(ln) for ln, hit in raw_lines.items() if hit} if isinstance(raw_lines, dict) else {int(ln) for ln in raw_lines}):
                norm_files[src_rel] = sorted(set(norm_files.get(src_rel, ())) | set(hits))
        cur_sha, prev = _file_sha256(root_p / norm_spec), cov_map["specs"].get(norm_spec)
        if not exact and isinstance(prev, dict) and prev.get("exact") is not False and isinstance(prev.get("files"), dict) and prev.get("sha256") == cur_sha:
            prev["ms"] = max(0, int(round(ms))); continue
        cov_map["specs"][norm_spec] = {"ms": max(0, int(round(ms))), "sha256": cur_sha, "files": norm_files, **({} if exact else {"exact": False})}
    save_coverage_map(root_p, cov_map)
    return cov_map


def record_spec_coverage(root: Path, spec_rel: str, cov_files: dict, ms: int, *, exact: bool = True) -> dict:
    return record_specs_coverage(root, [(spec_rel, cov_files, ms, exact)])


def discover_specs(root: Path, cfg=None) -> list[str]:
    root_p = Path(root)
    if not (patterns := [str(p) for p in as_list(_cfg_get(cfg, "test.specs"))]):
        if found := expand_globs(root_p, list(DEFAULT_SPEC_GLOBS), files=True): return [posix(p, root_p) for p in found]
        patterns = [str(p) for p in as_list(_cfg_get(cfg, "test.entries"))]
    if not patterns: return []
    expanded = [p.rstrip("/") + "/**/*.spec.luau" if not any(c in p for c in "*?[") and (root_p / p).is_dir() else p for p in patterns]
    return [posix(p, root_p) for p in expand_globs(root_p, expanded, files=True)]


def _is_global_config_change(rel_file: str, cfg=None) -> bool:
    if Path(rel_file).name in GLOBAL_INVALIDATION_NAMES or rel_file.endswith(".project.json"): return True
    return isinstance(setup := _cfg_get(cfg, "test.setup"), str) and bool(setup.strip()) and rel_file == setup.strip().replace("\\", "/").removeprefix("./")


def _specs_for_meta_change(mod_file: str, dg: DependencyGraph, specs_cov: dict[str, dict], all_spec_set: set[str]) -> set[str]:
    known = set(dg.forward) | all_spec_set
    if Path(mod_file).name == "init.meta.json":
        prefix = mod_file[: -len("init.meta.json")]
        targets = {c for c in known if not prefix or c.startswith(prefix)}
    else:
        stem = mod_file[: -len(".meta.json")]
        targets = {c for c in known if c.startswith(f"{stem}.") or c.startswith(f"{stem}/init.")}
    hit: set[str] = set()
    for target in targets:
        if target in all_spec_set: hit.add(target)
        hit.update(dg.dependents(target, transitive=True) & all_spec_set)
        hit.update(ns for ns, e in specs_cov.items() if ns in all_spec_set and isinstance(fm := e.get("files"), dict) and fm.get(target))
    return hit


def affected_specs_for_files(root: Path, cfg=None, modified_files=(), *, diff_lines: dict[str, set[int]] | None = None, all_specs: list[str] | None = None, dep_graph: DependencyGraph | None = None, cov_map: dict | None = None) -> list[str]:
    root_p = Path(root)
    all_spec_set, mod_set = {_norm_rel(s, root_p) for s in (discover_specs(root_p, cfg) if all_specs is None else all_specs)}, {_norm_rel(f, root_p) for f in modified_files}
    if not mod_set: return []
    if any(_is_global_config_change(f, cfg) for f in mod_set): return sorted(all_spec_set)
    dg = build_graph(root_p, cfg) if dep_graph is None else dep_graph
    loaded = load_coverage_map(root_p) if cov_map is None else cov_map
    specs_cov = {_norm_rel(k, root_p): v for k, v in (loaded.get("specs") or {}).items() if isinstance(v, dict)}
    norm_diff = {_norm_rel(k, root_p): v for k, v in diff_lines.items()} if diff_lines is not None else {}
    snap_lookup, affected = None, set()
    for mod in mod_set:
        if mod.endswith(".snap"):
            if snap_lookup is None:
                from sert import snapshots as snapshots_mod
                snap_lookup = {}
                for s in all_spec_set: snap_lookup.setdefault(_norm_rel(snapshots_mod.snapshot_path_for(root_p, s), root_p), []).append(s)
            affected.update(snap_lookup.get(mod, ()))
        elif mod.endswith(".meta.json"): affected.update(_specs_for_meta_change(mod, dg, specs_cov, all_spec_set))
        else:
            if mod in all_spec_set: affected.add(mod)
            affected.update(dg.dependents(mod, transitive=True) & all_spec_set)
            mod_lns = norm_diff.get(mod) if diff_lines is not None else None
            affected.update(ns for ns, e in specs_cov.items() if ns in all_spec_set and isinstance(fm := e.get("files"), dict) and isinstance(cl := fm.get(mod), list) and cl and (not mod_lns or bool(set(cl) & mod_lns)))
    return sorted(affected)


def affected_specs(root: Path, cfg=None, base_rev: str = "HEAD", all_specs: list[str] | None = None, *, diff_lines: dict[str, set[int]] | None = None, dep_graph: DependencyGraph | None = None, cov_map: dict | None = None) -> tuple[list[str], set[str]]:
    root_p = Path(root)
    resolved_diff = coverage_mod.git_diff_lines(root_p, base_rev) if diff_lines is None else diff_lines
    modified = {_norm_rel(f, root_p) for f in resolved_diff}
    return ([], set()) if not modified else (affected_specs_for_files(root_p, cfg, modified, diff_lines=resolved_diff, all_specs=all_specs, dep_graph=dep_graph, cov_map=cov_map), modified)


def covering_specs_for_line(root: Path, cfg, rel_file: str, line: int, all_specs: list[str], *, cov_map: dict | None = None, dep_graph: DependencyGraph | None = None) -> list[str]:
    root_p = Path(root)
    target, spec_set = _norm_rel(rel_file, root_p), {_norm_rel(s, root_p) for s in all_specs}
    loaded = load_coverage_map(root_p) if cov_map is None else cov_map
    specs_cov = {_norm_rel(k, root_p): v for k, v in (loaded.get("specs") or {}).items() if isinstance(v, dict)}
    exact_hits = {ns for ns, e in specs_cov.items() if ns in spec_set and isinstance(fm := e.get("files"), dict) and isinstance(cl := fm.get(target), list) and line in cl}
    dg = build_graph(root_p, cfg) if dep_graph is None else dep_graph
    hits = set(exact_hits) | ({target} if target in spec_set else set()) | (dg.dependents(target, transitive=True) & spec_set)
    return sorted(hits, key=lambda sp: ((0, int(ms), 0 if sp in exact_hits else 1, sp) if isinstance(e := specs_cov.get(sp), dict) and isinstance(ms := e.get("ms"), (int, float)) and not isinstance(ms, bool) else (1, sys.maxsize, 0 if sp in exact_hits else 1, sp)))
