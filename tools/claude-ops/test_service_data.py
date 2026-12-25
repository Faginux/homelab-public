"""Offline tests of service_data.py. They use only a temporary folder.

Run: python tools/claude-ops/test_service_data.py
"""

import contextlib
import io
import json
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import closing
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).parent))
import service_data  # noqa: E402


def run(*args):
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
        code = service_data.main([str(a) for a in args])
    return code, json.loads(out.getvalue())


class ServiceData(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name) / "data"
        self.store = Path(folder.name) / "store"
        (self.root / "db").mkdir(parents=True)
        (self.root / "logs").mkdir()
        (self.root / "settings.json").write_text('{"a": 1}')
        (self.root / "logs" / "x.log").write_text("log")
        # A live WAL database: the rows are in the -wal file, not in the main file.
        self.live = sqlite3.connect(self.root / "db" / "app.sqlite3")
        self.addCleanup(self.live.close)
        self.live.execute("pragma journal_mode=wal")
        self.live.execute("pragma wal_autocheckpoint=0")
        self.live.execute("create table spool(id integer primary key, name text)")
        self.live.executemany("insert into spool(name) values (?)", [("a",), ("b",), ("c",)])
        self.live.commit()

    def rows(self, path=None):
        with closing(sqlite3.connect(path or self.root / "db" / "app.sqlite3")) as db:
            return db.execute("select count(*) from spool").fetchone()[0]

    def make(self, *extra):
        code, result = run("backup", self.root, self.store, "--exclude", "logs", *extra)
        self.assertEqual(code, 0, result)
        return Path(result["backup"])

    def test_backup_includes_the_wal_and_skips_the_excluded_folder(self):
        made = self.make()
        self.assertEqual(self.rows(made / "db" / "app.sqlite3"), 3)
        self.assertFalse((made / "logs").exists())
        self.assertEqual([p.name for p in (made / "db").iterdir()], ["app.sqlite3"])

    def test_restore_takes_back_a_migration(self):
        made = self.make()
        self.live.execute("insert into spool(name) values ('new version')")
        self.live.execute("alter table spool add column extra text")
        self.live.commit()
        self.live.close()
        (self.root / "settings.json").write_text("changed")
        (self.root / "db" / "app.sqlite3-wal").write_bytes(b"old wal of the new version")
        code, result = run("restore", self.root, made)
        self.assertEqual(code, 0, result)
        self.assertEqual(self.rows(), 3)
        self.assertEqual((self.root / "settings.json").read_text(), '{"a": 1}')
        with closing(sqlite3.connect(self.root / "db" / "app.sqlite3")) as db:
            self.assertEqual([r[1] for r in db.execute("pragma table_info(spool)")], ["id", "name"])

    def test_restore_into_an_empty_folder(self):
        made = self.make()
        empty = self.store.parent / "copy"
        empty.mkdir()
        self.assertEqual(run("restore", empty, made)[0], 0)
        self.assertEqual(self.rows(empty / "db" / "app.sqlite3"), 3)

    def test_check_finds_an_empty_database(self):
        made = self.make()
        self.assertEqual(run("check", self.root, made, "--key", "db/app.sqlite3:spool")[0], 0)
        self.live.execute("insert into spool(name) values ('more')")
        self.live.commit()
        self.assertEqual(run("check", self.root, made, "--key", "db/app.sqlite3:spool")[0], 0)
        self.live.execute("delete from spool")
        self.live.commit()
        code, result = run("check", self.root, made, "--key", "db/app.sqlite3:spool")
        self.assertEqual(code, 1)
        self.assertIn("3 -> 0", result["error"])
        self.live.execute("drop table spool")
        self.live.commit()
        self.assertEqual(run("check", self.root, made, "--key", "db/app.sqlite3:spool")[0], 1)
        self.assertEqual(run("check", self.root, made, "--key", "db/app.sqlite3:nothing")[0], 1)

    def test_check_immutable_reads_a_database_that_is_open(self):
        self.live.execute("pragma wal_checkpoint(truncate)")
        made = self.make()
        self.live.execute("begin immediate")
        self.assertEqual(run("check", self.root, made, "--key", "db/app.sqlite3:spool", "--immutable")[0], 0)
        self.live.execute("delete from spool")
        self.live.commit()
        self.live.execute("pragma wal_checkpoint(truncate)")
        self.assertEqual(run("check", self.root, made, "--key", "db/app.sqlite3:spool", "--immutable")[0], 1)

    def test_check_finds_a_missing_database(self):
        made = self.make()
        self.live.close()
        (self.root / "db" / "app.sqlite3").unlink()
        self.assertEqual(run("check", self.root, made, "--key", "db/app.sqlite3:spool")[0], 1)

    def test_restore_refuses_a_bad_backup_and_changes_nothing(self):
        made = self.make()
        (made / "settings.json").write_text("damaged")
        (self.root / "settings.json").write_text("current")
        self.assertEqual(run("restore", self.root, made)[0], 1)
        self.assertEqual((self.root / "settings.json").read_text(), "current")
        partial = made.with_name(made.name + ".partial")
        made.rename(partial)
        self.assertEqual(run("restore", self.root, partial)[0], 1)

    def link_folder(self, link, target):
        try:
            link.symlink_to(target, target_is_directory=True)
        except OSError:  # Windows with no right to make a symlink: a junction has the same risk
            subprocess.run(["cmd", "/c", "mklink", "/J", str(link), str(target)], check=True, capture_output=True)

    def test_restore_never_writes_through_a_link(self):
        made = self.make()
        self.live.close()
        outside = self.store.parent / "outside"
        outside.mkdir()
        (outside / "app.sqlite3").write_text("host file")
        (self.root / "settings.json").write_text("current")
        (self.root / "db").rename(self.root / "db-old")
        self.link_folder(self.root / "db", outside)
        code, result = run("restore", self.root, made)
        self.assertEqual(code, 1)
        self.assertIn("is a link", result["error"])
        self.assertEqual((outside / "app.sqlite3").read_text(), "host file")
        self.assertEqual((self.root / "settings.json").read_text(), "current")
        self.assertEqual(run("check", self.root, made, "--key", "db/app.sqlite3:spool")[0], 1)
        self.assertEqual(run("backup", self.root, self.store)[0], 1)

    def test_keep_deletes_only_old_complete_backups(self):
        (self.store / "notes").mkdir(parents=True)
        (self.store / "20200101-000000.partial").mkdir()
        made = []
        for _ in range(4):
            made.append(self.make("--keep", "2"))
            time.sleep(1.1)
        names = {p.name for p in self.store.iterdir()}
        self.assertEqual(names, {"notes", "20200101-000000.partial", made[2].name, made[3].name})

    def test_refusals(self):
        self.assertEqual(run("backup", self.root, self.root / "in")[0], 1)
        self.assertEqual(run("backup", self.root / "missing", self.store)[0], 1)
        empty = self.store.parent / "empty"
        empty.mkdir()
        self.assertEqual(run("backup", empty, self.store)[0], 1)


if __name__ == "__main__":
    unittest.main()
