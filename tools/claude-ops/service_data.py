#!/usr/bin/env python3
"""Backup, check and restore of the data folder of one service.

ClaudeOps.psm1 runs this file on the host of the service (Linux or Windows, Python 3.12 or
newer, standard library only). It prints one JSON object. Exit code 0 means OK.

  backup  ROOT STORE [--exclude GLOB]... [--keep N]  copy ROOT into STORE/<time>
  check   ROOT BACKUP --key DB:TABLE... [--immutable]  row counts of ROOT not lower than in BACKUP
  restore ROOT BACKUP                                put the files of BACKUP back into ROOT

A SQLite database is copied with the SQLite backup function, so its -wal file is included.
A backup is complete only when its folder has the final name: an interrupted one ends with
".partial" and restore refuses it. The output has names, sizes and row counts, never content.
"""

import argparse
import fnmatch
import hashlib
import json
import os
import re
import shutil
import sqlite3
import sys
import tempfile
from contextlib import closing
from datetime import datetime
from pathlib import Path

MANIFEST = "manifest.json"
SQLITE_MAGIC = b"SQLite format 3\x00"
SIDE_FILES = ("-wal", "-shm", "-journal")
STAMP = re.compile(r"^\d{8}-\d{6}$")


class DataError(Exception):
    """A problem that the caller must see. The text never has file content."""


def is_link(path: Path) -> bool:
    return path.is_symlink() or path.is_junction()


def refuse_links(root: Path, rel: Path) -> None:
    """The container can write in ROOT, so it can put a link there. Never write through a link."""
    here = root
    for part in rel.parts:
        here = here / part
        if is_link(here):
            raise DataError(f"{here.relative_to(root).as_posix()} is a link")
    if not (root / rel).parent.resolve().is_relative_to(root.resolve()):
        raise DataError(f"{rel.as_posix()} is outside the folder")


def is_sqlite(path: Path) -> bool:
    with path.open("rb") as handle:
        return handle.read(len(SQLITE_MAGIC)) == SQLITE_MAGIC


def sha256(path: Path) -> str:
    with path.open("rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def open_read_only(path: Path) -> sqlite3.Connection:
    return sqlite3.connect(f"{path.resolve().as_uri()}?mode=ro", uri=True, timeout=30)


def table_counts(path: Path, immutable: bool = False) -> dict[str, int]:
    """Row count of each table. Also proves that SQLite can read the file.

    immutable: for a database that a container on Docker Desktop has open. Windows and the
    container do not see the locks of each other, so this mode uses no lock and no -shm file.
    It does not see rows that are only in the -wal file.
    """
    connect = sqlite3.connect(f"{path.resolve().as_uri()}?immutable=1", uri=True) if immutable else open_read_only(path)
    with closing(connect) as db:
        # A page that changes during the read can fail this check, so only a quiet file gets it.
        if not immutable and db.execute("pragma quick_check").fetchone()[0] != "ok":
            raise DataError(f"{path.name}: quick_check failed")
        names = [r[0] for r in db.execute("select name from sqlite_master where type='table' and name not like 'sqlite_%'")]
        counts = {}
        for name in names:
            quoted = name.replace('"', '""')
            counts[name] = db.execute(f'select count(*) from "{quoted}"').fetchone()[0]
        return counts


def source_files(root: Path, excludes: list[str]) -> list[Path]:
    """Files of ROOT, relative, without the excluded names. A link is an error: it can point outside."""
    found = []
    for folder, folders, files in os.walk(root):
        here = Path(folder)
        for name in list(folders):
            rel = (here / name).relative_to(root)
            if any(fnmatch.fnmatch(rel.as_posix(), pattern) for pattern in excludes):
                folders.remove(name)
            elif is_link(here / name):
                raise DataError(f"{rel.as_posix()} is a link")
        for name in files:
            rel = (here / name).relative_to(root)
            if any(fnmatch.fnmatch(rel.as_posix(), pattern) for pattern in excludes):
                continue
            if is_link(here / name):
                raise DataError(f"{rel.as_posix()} is a link")
            found.append(rel)
    return sorted(found)


def side_file_of(rel: Path, databases: set[str]) -> bool:
    return any(rel.as_posix().endswith(s) and rel.as_posix()[: -len(s)] in databases for s in SIDE_FILES)


def backup(root: Path, store: Path, excludes: list[str], keep: int) -> dict:
    if not root.is_dir():
        raise DataError(f"{root} is not a folder")
    if store.resolve().is_relative_to(root.resolve()):
        raise DataError("the backup folder is inside the data folder")
    store.mkdir(parents=True, exist_ok=True)
    os.chmod(store, 0o700)
    target = store / datetime.now().strftime("%Y%m%d-%H%M%S")
    partial = target.with_name(target.name + ".partial")
    if target.exists():
        raise DataError(f"{target} exists")
    partial.mkdir(mode=0o700)

    files = source_files(root, excludes)
    databases = {rel.as_posix() for rel in files if is_sqlite(root / rel)}
    entries, counts = [], {}
    for rel in files:
        if side_file_of(rel, databases):
            continue  # the SQLite copy already includes it
        copy = partial / rel
        copy.parent.mkdir(parents=True, exist_ok=True)
        if rel.as_posix() in databases:
            with closing(open_read_only(root / rel)) as src, closing(sqlite3.connect(copy)) as dst:
                src.backup(dst)
            shutil.copymode(root / rel, copy)
            counts[rel.as_posix()] = table_counts(copy)
        else:
            shutil.copy2(root / rel, copy)
        entries.append({"path": rel.as_posix(), "size": copy.stat().st_size, "sha256": sha256(copy)})
    if not entries:
        raise DataError("the data folder has no file to copy")

    manifest = {"root": str(root), "files": entries, "tables": counts}
    (partial / MANIFEST).write_text(json.dumps(manifest, indent=1), encoding="utf-8")
    partial.rename(target)

    # Only complete backups of this script, oldest first. Never another name.
    complete = sorted(p for p in store.iterdir() if p.is_dir() and STAMP.match(p.name) and (p / MANIFEST).is_file())
    removed = []
    for old in complete[:-keep]:
        shutil.rmtree(old)
        removed.append(old.name)
    return {"backup": str(target), "files": len(entries), "bytes": sum(e["size"] for e in entries), "databases": sorted(databases), "removed": removed}


def read_manifest(backup_dir: Path) -> dict:
    if not STAMP.match(backup_dir.name) or not (backup_dir / MANIFEST).is_file():
        raise DataError(f"{backup_dir} is not a complete backup")
    return json.loads((backup_dir / MANIFEST).read_text(encoding="utf-8"))


def check(root: Path, backup_dir: Path, keys: list[str], immutable: bool = False) -> dict:
    """The typical failure is a healthy container with an empty database."""
    manifest = read_manifest(backup_dir)
    rows, problems, now = [], [], {}
    for key in keys:
        name, _, table = key.rpartition(":")
        before = manifest["tables"].get(name, {}).get(table)
        if before is None:
            raise DataError(f"{key} is not in the backup")
        if name not in now:
            refuse_links(root, Path(name))
            now[name] = table_counts(root / name, immutable) if (root / name).is_file() else {}
        after = now[name].get(table)
        rows.append({"key": key, "before": before, "after": after})
        if after is None or after < before:
            problems.append(f"{key}: {before} -> {after}")
    if problems:
        raise DataError("rows are missing: " + ", ".join(problems))
    return {"rows": rows}


def restore(root: Path, backup_dir: Path) -> dict:
    """The service must be stopped. Checks the whole backup before the first change."""
    manifest = read_manifest(backup_dir)
    if not root.is_dir():
        raise DataError(f"{root} is not a folder")
    for entry in manifest["files"]:
        rel = Path(entry["path"])
        if rel.is_absolute() or ".." in rel.parts:
            raise DataError("the backup has a path outside the folder")
        if sha256(backup_dir / rel) != entry["sha256"]:
            raise DataError(f"{entry['path']}: the backup changed after it was made")
        for suffix in ("", *SIDE_FILES):
            refuse_links(root, Path(entry["path"] + suffix))
    for entry in manifest["files"]:
        target = root / entry["path"]
        target.parent.mkdir(parents=True, exist_ok=True)
        refuse_links(root, Path(entry["path"]))
        # mkstemp makes a new file with a random name, so a link that waits there has no effect.
        handle, name = tempfile.mkstemp(prefix=".claude-ops-restore-", dir=target.parent)
        temporary = Path(name)
        with os.fdopen(handle, "wb") as out, (backup_dir / entry["path"]).open("rb") as source:
            shutil.copyfileobj(source, out)
        shutil.copystat(backup_dir / entry["path"], temporary)
        if entry["path"] in manifest["tables"]:
            # An old -wal file on a restored database would put the new rows back.
            for suffix in SIDE_FILES:
                Path(str(target) + suffix).unlink(missing_ok=True)
        os.replace(temporary, target)
    for entry in manifest["files"]:
        if sha256(root / entry["path"]) != entry["sha256"]:
            raise DataError(f"{entry['path']}: the restored file is different")
    for name, tables in manifest["tables"].items():
        if table_counts(root / name) != tables:
            raise DataError(f"{name}: the restored database has other row counts")
    return {"restored": len(manifest["files"]), "databases": sorted(manifest["tables"])}


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="Backup, check and restore of one data folder")
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("backup")
    p.add_argument("root", type=Path)
    p.add_argument("store", type=Path)
    p.add_argument("--exclude", action="append", default=[])
    p.add_argument("--keep", type=int, default=3, choices=range(1, 31), metavar="N")
    p = commands.add_parser("check")
    p.add_argument("root", type=Path)
    p.add_argument("backup", type=Path)
    p.add_argument("--key", action="append", required=True)
    p.add_argument("--immutable", action="store_true")
    p = commands.add_parser("restore")
    p.add_argument("root", type=Path)
    p.add_argument("backup", type=Path)
    args = parser.parse_args(argv)
    try:
        if args.command == "backup":
            result = backup(args.root, args.store, args.exclude, args.keep)
        elif args.command == "check":
            result = check(args.root, args.backup, args.key, args.immutable)
        else:
            result = restore(args.root, args.backup)
    except (DataError, OSError, sqlite3.Error, ValueError) as error:
        print(json.dumps({"ok": False, "error": str(error)}))
        print(f"service_data: {error}", file=sys.stderr)
        return 1
    print(json.dumps({"ok": True, **result}))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
