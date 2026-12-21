#!/usr/bin/env python3
"""Logical snapshot + compare for the environment idempotence proof (ENV2-4).

A snapshot captures, for one stack_dir + media_dir pair:
  - logical (not file-byte) hash of every table of the tracker DB
    (anime-data/anideck.db) and hub DB (hub-data/event-hub.db), plus the
    schema hash, per-table counts and the episodes has_file projection;
  - the file trees of <stack_dir>/dados/animes (destination library),
    <media_dir>/downloads and <media_dir>/animes: relative path, size and
    sha256 per file, directory list, symlink targets (never followed).

compare A B exits 0 iff both snapshots are logically equal, 1 naming every
divergence (what changed, was added or removed). Refuses (exit 2, naming the
target) any stack_dir/media_dir resolving under /opt/stacks: snapshots are
for temporary proof stacks only, never production targets (PROV-10).

Usage:
  env-idempotence-snapshot.py snapshot STACK_DIR MEDIA_DIR OUT.json
  env-idempotence-snapshot.py compare BEFORE.json AFTER.json
"""
import hashlib
import json
import sqlite3
import sys
from pathlib import Path

PRODUCTION_ROOT = Path("/opt/stacks").resolve()
DB_RELATIVES = ("anime-data/anideck.db", "hub-data/event-hub.db")


def refuse_production(path: Path, label: str) -> None:
    resolved = path.resolve()
    if resolved == PRODUCTION_ROOT or PRODUCTION_ROOT in resolved.parents:
        print(f"RECUSADO {label} sob producao: {resolved} (raiz recusada: /opt/stacks)")
        sys.exit(2)


def canon(value):
    if isinstance(value, bytes):
        return ["bytes", len(value), hashlib.sha256(value).hexdigest()]
    if isinstance(value, (list, tuple)):
        return [canon(v) for v in value]
    return value


def sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def db_snapshot(db_path: Path) -> dict:
    if not db_path.is_file():
        return {"exists": False}
    uri = f"file:{db_path}?mode=ro"
    con = sqlite3.connect(uri, uri=True)
    try:
        cur = con.cursor()
        schema_rows = cur.execute(
            "SELECT type, name, tbl_name, sql FROM sqlite_master "
            "WHERE name NOT LIKE 'sqlite_stat%' ORDER BY name, type"
        ).fetchall()
        schema_sha = sha256_text(json.dumps([canon(r) for r in schema_rows], sort_keys=True))
        tables = {}
        table_names = [r[1] for r in schema_rows if r[0] == "table" and r[1] != "sqlite_master"]
        for name in table_names:
            quoted = '"' + name.replace('"', '""') + '"'
            rows = cur.execute(f"SELECT * FROM {quoted}").fetchall()
            lines = sorted(
                json.dumps(canon(list(row)), ensure_ascii=False, sort_keys=True) for row in rows
            )
            tables[name] = {"count": len(rows), "sha256": sha256_text("\n".join(lines))}
        out = {
            "exists": True,
            "schema_sha256": schema_sha,
            "user_version": cur.execute("PRAGMA user_version").fetchone()[0],
            "tables": tables,
        }
        if "episodes" in tables:
            cols = [r[1] for r in cur.execute('PRAGMA table_info("episodes")').fetchall()]
            if "has_file" in cols:
                picked = [c for c in ("id", "series_id", "season", "number") if c in cols]
                sel = ", ".join('"' + c + '"' for c in picked)
                with_file = cur.execute(
                    f'SELECT {sel} FROM "episodes" WHERE "has_file" = 1 ORDER BY "id"'
                ).fetchall()
                out["episodes_has_file"] = {
                    "columns": picked,
                    "with_file_count": len(with_file),
                    "with_file": [canon(list(r)) for r in with_file],
                }
        return out
    finally:
        con.close()


def tree_snapshot(root: Path) -> dict:
    if not root.exists() and not root.is_symlink():
        return {"exists": False}
    files = {}
    dirs = []
    links = {}
    for path in sorted(root.rglob("*")):
        rel = path.relative_to(root).as_posix()
        if path.is_symlink():
            links[rel] = path.readlink().as_posix()
        elif path.is_dir():
            dirs.append(rel)
        elif path.is_file():
            digest = hashlib.sha256()
            size = 0
            with path.open("rb") as handle:
                for chunk in iter(lambda: handle.read(1 << 20), b""):
                    digest.update(chunk)
                    size += len(chunk)
            files[rel] = {"size": size, "sha256": digest.hexdigest()}
    return {"exists": True, "dirs": sorted(dirs), "files": files, "symlinks": links}


def snapshot(stack_dir: Path, media_dir: Path) -> dict:
    return {
        "stack_dir": str(stack_dir.resolve()),
        "media_dir": str(media_dir.resolve()),
        "dbs": {rel: db_snapshot(stack_dir / rel) for rel in DB_RELATIVES},
        "trees": {
            "dados-animes": tree_snapshot(stack_dir / "dados" / "animes"),
            "downloads": tree_snapshot(media_dir / "downloads"),
            "media-animes": tree_snapshot(media_dir / "animes"),
        },
    }


def compare(before: dict, after: dict) -> list:
    problems = []
    for key in ("stack_dir", "media_dir"):
        if before.get(key) != after.get(key):
            problems.append(f"DIVERGE {key}: {before.get(key)!r} != {after.get(key)!r}")
    for db_name in sorted(set(before.get("dbs", {})) | set(after.get("dbs", {}))):
        b = (before.get("dbs") or {}).get(db_name) or {}
        a = (after.get("dbs") or {}).get(db_name) or {}
        if b.get("exists") != a.get("exists"):
            problems.append(f"DIVERGE db {db_name} exists: {b.get('exists')} -> {a.get('exists')}")
            continue
        if not b.get("exists"):
            continue
        for field in ("schema_sha256", "user_version"):
            if b.get(field) != a.get(field):
                problems.append(f"DIVERGE db {db_name} {field}: {b.get(field)!r} -> {a.get(field)!r}")
        bt, at = b.get("tables") or {}, a.get("tables") or {}
        for table in sorted(set(bt) | set(at)):
            if table not in bt:
                problems.append(f"DIVERGE db {db_name} tabela {table}: surgiu ({at[table]['count']} linhas)")
            elif table not in at:
                problems.append(f"DIVERGE db {db_name} tabela {table}: sumiu ({bt[table]['count']} linhas)")
            elif bt[table] != at[table]:
                problems.append(
                    f"DIVERGE db {db_name} tabela {table}: count {bt[table]['count']} -> "
                    f"{at[table]['count']}, sha256 {bt[table]['sha256'][:12]} -> {at[table]['sha256'][:12]}"
                )
        if b.get("episodes_has_file") != a.get("episodes_has_file"):
            bh = b.get("episodes_has_file") or {}
            ah = a.get("episodes_has_file") or {}
            problems.append(
                f"DIVERGE db {db_name} episodes has_file: with_file "
                f"{bh.get('with_file_count')} -> {ah.get('with_file_count')} "
                f"(ids {bh.get('with_file')} -> {ah.get('with_file')})"
            )
    for tree_name in sorted(set(before.get("trees", {})) | set(after.get("trees", {}))):
        b = (before.get("trees") or {}).get(tree_name) or {}
        a = (after.get("trees") or {}).get(tree_name) or {}
        if b.get("exists") != a.get("exists"):
            problems.append(f"DIVERGE arvore {tree_name} exists: {b.get('exists')} -> {a.get('exists')}")
            continue
        if not b.get("exists"):
            continue
        bf, af = b.get("files") or {}, a.get("files") or {}
        for rel in sorted(set(bf) | set(af)):
            if rel not in bf:
                problems.append(f"DIVERGE arvore {tree_name}: arquivo novo {rel}")
            elif rel not in af:
                problems.append(f"DIVERGE arvore {tree_name}: arquivo removido {rel}")
            elif bf[rel] != af[rel]:
                problems.append(
                    f"DIVERGE arvore {tree_name}: arquivo alterado {rel} "
                    f"(size {bf[rel]['size']} -> {af[rel]['size']}, sha256 difere)"
                )
        if b.get("dirs") != a.get("dirs"):
            problems.append(f"DIVERGE arvore {tree_name}: dirs {b.get('dirs')} -> {a.get('dirs')}")
        if b.get("symlinks") != a.get("symlinks"):
            problems.append(f"DIVERGE arvore {tree_name}: symlinks {b.get('symlinks')} -> {a.get('symlinks')}")
    return problems


def main(argv) -> int:
    if len(argv) == 5 and argv[1] == "snapshot":
        stack_dir, media_dir, out = Path(argv[2]), Path(argv[3]), Path(argv[4])
        refuse_production(stack_dir, "stack_dir")
        refuse_production(media_dir, "media_dir")
        data = snapshot(stack_dir, media_dir)
        out.write_text(json.dumps(data, ensure_ascii=False, indent=1, sort_keys=True) + "\n")
        print(f"SNAPSHOT {out} stack_dir={data['stack_dir']} media_dir={data['media_dir']}")
        return 0
    if len(argv) == 4 and argv[1] == "compare":
        before = json.loads(Path(argv[2]).read_text())
        after = json.loads(Path(argv[3]).read_text())
        problems = compare(before, after)
        for problem in problems:
            print(problem)
        if problems:
            print(f"COMPARE divergencias={len(problems)}")
            return 1
        print("COMPARE igual (DB logico, has_file, downloads e dados/animes intactos)")
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
