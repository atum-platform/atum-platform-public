"""Standalone POSIX seam for held_backup.py. Only synthetic files and stdlib."""
from contextlib import closing, nullcontext
import importlib.util
import json
import os
from pathlib import Path
import select
import signal
import sqlite3
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch
import zipfile


spec = importlib.util.spec_from_file_location('held', Path(__file__).with_name('held_backup.py'))
held = importlib.util.module_from_spec(spec)
spec.loader.exec_module(held)


class Selection:
    _IMPORT_SKIP_NAMES = set()
    _backup_operation_lock = staticmethod(lambda home: nullcontext())
    _write_zip_file = staticmethod(zipfile.ZipFile.write)

    @staticmethod
    def _iter_backup_files(home, archive, profile_only):
        return [(p, p.relative_to(home)) for p in home.rglob('*') if p.is_file()]

    def _safe_copy_db(self, src, dst, *, timeout_seconds):
        # Native fallback must run under the hold, including other live DBs.
        if not self.holding.exists():
            raise RuntimeError('copy_outside_hold')
        with closing(sqlite3.connect(src)) as source, closing(sqlite3.connect(dst)) as target:
            source.backup(target)
        return True


class HeldWalTests(unittest.TestCase):
    payload_mib = 1

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.home = self.root / 'profile #1'
        self.native = Selection()
        self.native.holding = self.root / 'holding'
        self.store = self.home / 'platforms/matrix/store/journal.sqlite3'
        self.store.parent.mkdir(parents=True)
        self.state = self.home / 'state.db'
        self.output = self.root / 'result.zip'
        self.live = (self.store, self.state, self.home / 'kanban.db')
        for path in self.live:
            with closing(sqlite3.connect(path)) as db:
                db.execute('CREATE TABLE marker(value)')
                db.execute('INSERT INTO marker VALUES (0)')
                if path == self.state:
                    db.execute('CREATE TABLE payload(data)')
                    db.execute('INSERT INTO payload VALUES (zeroblob(?))', (self.payload_mib << 20,))
                db.commit()
                self.assertEqual(db.execute('PRAGMA journal_mode=WAL').fetchone(), ('wal',))
        self.plan = held.NativeSnapshot(self.home, self.store, self.native)
        self.after = lambda: None

    async def hold(self, store, command):
        self.work, = self.root.glob('.held-backup-*')
        flag = self.native.holding
        flag.touch()
        started = time.monotonic()
        subprocess.run(command, check=True, timeout=2)
        elapsed = time.monotonic() - started
        flag.unlink()
        self.after()
        print(json.dumps({'hold_seconds': elapsed}))

    def capture(self):
        return held.capture(self.store, self.output, self.plan, self.hold)

    def assert_clean(self):
        self.assertFalse(self.output.exists())
        self.assertFalse(list(self.root.glob('.held-backup-*')))
        with closing(sqlite3.connect(self.state, timeout=0)) as writer:
            self.assertEqual(writer.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchone()[0], 0)

    def test_held_projection_survives_write_and_checkpoint(self):
        # Open writers after fork. The held values are committed only in WAL.
        original = self.plan.refresh
        writers = []
        def refresh():
            for path in self.live:
                db = sqlite3.connect(path, timeout=0, isolation_level=None)
                writers.append(db)
                self.addCleanup(db.close)
                db.execute('UPDATE marker SET value=1')
            original()
        self.plan.refresh = refresh
        def after():
            self.assertFalse((self.work / 'databases/state.db').exists())
            start = time.monotonic()
            for writer in writers:
                writer.execute('UPDATE marker SET value=2')
            self.write_time = time.monotonic() - start
            self.assertEqual(writers[1].execute('SELECT value FROM marker').fetchone(), (2,))
            self.assertEqual(writers[1].execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchone()[0], 1)
        self.after = after
        receipt = self.capture()
        self.assertLess(receipt['hold_seconds'], 2)
        self.assertIn('state_materialize_seconds', receipt)
        self.assertEqual(writers[1].execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchone()[0], 0)
        with zipfile.ZipFile(self.output) as archive:
            self.assertCountEqual(archive.namelist(), [str(p.relative_to(self.home)) for p in self.live])
            for path in self.live:
                restored = archive.extract(str(path.relative_to(self.home)), self.root / 'restored')
                with closing(sqlite3.connect(restored)) as db:
                    self.assertEqual(db.execute('SELECT value FROM marker').fetchall(), [(1,)])
                    if path == self.state:
                        self.assertEqual(db.execute('SELECT length(data) FROM payload').fetchone(),
                                         (self.payload_mib << 20,))
                        self.assertEqual(os.stat(restored).st_size, path.stat().st_size)
        if self.payload_mib > 1:
            print(json.dumps({**receipt, 'write_seconds': self.write_time, 'bytes': self.state.stat().st_size}))

    def test_rollback_state_copied_under_hold(self):
        with closing(sqlite3.connect(self.state)) as writer:
            writer.execute('PRAGMA journal_mode=DELETE')
        def after():
            self.assertTrue((self.work / 'databases/state.db').is_file())
            with closing(sqlite3.connect(self.state, timeout=0, isolation_level=None)) as writer:
                writer.execute('UPDATE marker SET value=2')
        self.after = after
        self.assertNotIn('state_materialize_seconds', self.capture())
        with zipfile.ZipFile(self.output) as archive:
            with closing(sqlite3.connect(archive.extract('state.db', self.root))) as db:
                self.assertEqual(db.execute('SELECT value FROM marker').fetchone(), (0,))

    def test_bulk_refusal_precedes_copy(self):
        marker = self.root / 'attempted'
        self.plan.materialize = marker.touch
        self.after = (self.home / 'new').touch
        with self.assertRaisesRegex(RuntimeError, 'file_set_changed'):
            self.capture()
        self.assertFalse(marker.exists())
        self.assert_clean()

    def test_interrupted_or_invalid_image_never_promotes(self):
        for fault in ('interrupted', 'truncated', 'collision', 'lost_pin', 'space', 'replaced'):
            def faulty():
                path = self.plan.dbroot / 'state.db'
                if fault == 'lost_pin':
                    self.plan.reader.rollback()
                if fault == 'collision':
                    path.touch()
                if fault == 'replaced':
                    self.state.rename(self.root / 'original.db')
                    self.state.touch()
                if fault == 'interrupted':
                    path.write_bytes(b'partial')
                    raise InterruptedError()
                if fault == 'space':
                    with patch.object(held.shutil, 'disk_usage') as usage:
                        usage.return_value.free = 0
                        return copy()
                stamp = copy()
                if fault == 'truncated':
                    path.write_bytes(b'partial')
                return stamp
            self.plan = held.NativeSnapshot(self.home, self.store, self.native)
            copy = self.plan.materialize
            self.plan.materialize = faulty
            with self.subTest(fault=fault), self.assertRaises(RuntimeError):
                self.capture()
            self.assert_clean()

    def test_worker_timeout_discards(self):
        self.plan.materialize = signal.pause
        with patch.object(held, 'STATE_SECONDS', 1), self.assertRaises(RuntimeError):
            self.capture()
        self.assert_clean()

    def test_parent_death_drops_pin_and_private_work(self):
        read, write = os.pipe()
        def block():
            (self.plan.dbroot / 'state.db').write_bytes(b'partial')
            os.write(write, b'1')
            signal.pause()
        self.plan.materialize = block
        pid = os.fork()
        if pid == 0:
            try:
                self.capture()
            finally:
                os._exit(1)
        os.close(write)
        try:
            self.assertTrue(select.select([read], [], [], 5)[0])
            self.assertEqual(os.read(read, 1), b'1')
        finally:
            os.close(read)
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        until = time.monotonic() + 5
        while list(self.root.glob('.held-backup-*')) and time.monotonic() < until:
            time.sleep(.02)
        self.assert_clean()
