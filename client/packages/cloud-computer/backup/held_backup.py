"""Guest adapter: stage native bulk files before the unchanged <=2s DB hold.

Uses native backup selection, ZIP writer and WAL-safe SQLite online backup.
No TTL extension or renewal. The host sends this trusted helper over Docker exec.
"""
import hashlib
import shutil
import argparse
import asyncio
from contextlib import closing, redirect_stdout, redirect_stderr, suppress
import io
import json
import math
import random
import os
from pathlib import Path
import select
import shlex
import signal
import sqlite3
import stat
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import zipfile


RETRY_SECONDS = 600
COLD_SECONDS = 180
# Four 1 GiB bulk passes at a conservative 4 MiB/s, plus filesystem overhead.
BULK_SECONDS = 60 + 4 * (1024 ** 3 // (4 * 1024 ** 2))
# Limit the lifetime of the reader (which can defer WAL recycling) and
# the private SQLite image independently of the outer retry/ZIP budgets.
STATE_SECONDS = 60
STATE_MAX_BYTES = 1024 ** 3


def backup_args(output):
    return SimpleNamespace(output=str(output), profile_only=True, keep=0)


def duration(value):
    if type(value) not in (int, float) or not math.isfinite(value) or not 0 <= value < 2:
        raise TimeoutError('native_capture_over_budget')
    return value


class NativeSnapshot:
    """Native selection/writer + SQLite backup at one held intake frontier.

    Bulk files must remain unchanged across staging and the held DB frontier.
    This is an optimistic capture: any observed mutation refuses the generation.
    """
    def __init__(self, home, store, native, deadline=None):
        self.home, self.store, self.native = Path(home), Path(store), native
        self.metrics = {}
        self.deadline = deadline
        self.lock = None
        self.reader = None
        self.state_stamp = None

    def timed(self, phase, action):
        began = time.monotonic()
        try:
            return action()
        finally:
            self.metrics[phase + '_seconds'] = time.monotonic() - began
            # Atomic progress persists even when native expiry kills the worker.
            if hasattr(self, 'progress'):
                partial = self.progress.with_suffix('.partial')
                partial.write_text(json.dumps(self.metrics))
                partial.replace(self.progress)

    def entries(self):
        entries = dict(self.native._iter_backup_files(
            self.home, self.archive, profile_only=True))
        # Native walk skips symlinks; intake identity may be a mounted binding.
        entries[self.store] = self.store.relative_to(self.home)
        # The kit mounts operator plugins read-only (runtime.py); writable
        # plugins and all owner stores remain native-selected, even on 9p.
        # Filesystem errors propagate, preventing a silent incomplete capture.
        if os.statvfs(self.home).f_flag & os.ST_RDONLY:
            raise RuntimeError('native_capture_home_readonly')
        operator = {p for p, rel in entries.items()
                    if rel.parts[0] == 'plugins'
                    and os.statvfs(p).f_flag & os.ST_RDONLY}
        self.skipped_files = {'kit_readonly_plugin': len(operator)}
        entries = {p: rel for p, rel in entries.items() if p not in operator}
        dbs = {p for p in entries if p.suffix in ('.db', '.sqlite3', '.sqlite')}
        return {p: rel for p, rel in entries.items()
                if rel.parts[0] != 'logs' and not any(
                    str(p).endswith(suffix) and Path(str(p)[:-len(suffix)]) in dbs
                    for suffix in ('-wal', '-shm', '-journal'))}

    def stable_files(self, files):
        return {p: rel for p, rel in files.items()
                if p.name not in self.native._IMPORT_SKIP_NAMES}

    def close(self):
        if self.lock is not None:
            self.lock.__exit__(None, None, None)
            self.lock = None

    def live_db(self, p, rel):
        # Native built-ins: board stores and the holographic/RetainDB providers.
        # Other providers with active WAL/journals are discovered below.
        return (p == self.store or rel in (Path('state.db'), Path('cron/executions.db'),
                                         Path('kanban.db'), Path('memory_store.db'),
                                         Path('retaindb_queue.db'))
                or rel.parts[:2] == ('kanban', 'boards')
                or any(Path(str(p) + suffix).exists() for suffix in ('-wal', '-journal')))


    @staticmethod
    def stamp(path):
        st = path.stat(follow_symlinks=False)
        return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)

    def prepare(self, archive):
        lock = self.native._backup_operation_lock(self.home)
        lock.__enter__()
        self.lock = lock
        if self.deadline:
            self.deadline(BULK_SECONDS)
        self.copy_kwargs = self.one_step()
        self.archive = archive
        self.progress = archive.with_name('phases.json')
        self.bulk = archive.with_name('bulk')
        self.bulk.mkdir(mode=0o700)
        self.dbroot = archive.with_name('databases')
        self.dbroot.mkdir(mode=0o700)
        self.files = self.timed('scan', self.entries)
        self.dbs = {p: rel for p, rel in self.files.items()
                    if p.suffix in ('.db', '.sqlite3', '.sqlite') and self.live_db(p, rel)}
        if self.store not in self.dbs or self.home / 'state.db' not in self.dbs:
            raise RuntimeError('native_capture_missing_database')
        self.state_id = self.state_identity()
        self.stamps = {}
        self.hashes = {}
        self.staged = {}
        for p, rel in self.dbs.items():
            (self.dbroot / rel).parent.mkdir(parents=True, exist_ok=True)
        def stage_bulk():
            for p, rel in self.files.items():
                if p not in self.dbs:
                    try:
                        self.stage(p, rel)
                    except RuntimeError as error:
                        if str(error) != 'native_capture_bulk_changed':
                            raise
        self.timed('bulk_stage', stage_bulk)

    def stage(self, p, rel):
        if p not in self.staged:
            fd, name = tempfile.mkstemp(dir=self.bulk)
            os.close(fd)
            self.staged[p] = Path(name)
        target = self.staged[p]
        self.stamps.pop(p, None)
        self.hashes.pop(p, None)
        before = self.stamp(p)
        with zipfile.ZipFile(target, 'w', zipfile.ZIP_DEFLATED, strict_timestamps=False) as z:
            self.native._write_zip_file(z, p, str(rel))
            with z.open(str(rel)) as stream:
                digest = hashlib.file_digest(stream, 'sha256').digest()
        if p.name not in self.native._IMPORT_SKIP_NAMES and self.stamp(p) != before:
            raise RuntimeError('native_capture_bulk_changed')
        self.staged[p] = target
        self.stamps[p], self.hashes[p] = before, digest

    def check_bulk_db(self, p):
        if p.suffix in ('.db', '.sqlite3', '.sqlite') and any(
                Path(str(p) + suffix).exists() for suffix in ('-wal', '-journal')):
            raise RuntimeError('native_capture_bulk_changed')

    def refresh(self):
        def restage():
            for _ in range(3):
                current = self.entries()
                # The already forked worker owns this DB list. New live DBs need
                # a fresh worker, while ordinary bulk membership is absorbable.
                if any(p not in current for p in self.dbs) or any(
                        p not in self.dbs and p.suffix in ('.db', '.sqlite3', '.sqlite')
                        and self.live_db(p, rel) and p not in self.files
                        for p, rel in current.items()):
                    raise RuntimeError('native_capture_file_set_changed')
                for p in self.files.keys() - current.keys():
                    self.stamps.pop(p, None)
                    self.hashes.pop(p, None)
                    staged = self.staged.pop(p, None)
                    if staged is not None:
                        staged.unlink(missing_ok=True)
                self.files = current
                changed = []
                for p in self.files.keys() - self.dbs.keys():
                    if p not in self.stamps or (p.name not in self.native._IMPORT_SKIP_NAMES
                                               and self.stamp(p) != self.stamps[p]):
                        changed.append(p)
                    self.check_bulk_db(p)
                if not changed:
                    return
                for p in changed:
                    try:
                        self.stage(p, self.files[p])
                    except FileNotFoundError:
                        pass  # next bounded pass absorbs deletion
                    except RuntimeError as error:
                        if str(error) != 'native_capture_bulk_changed':
                            raise
            raise RuntimeError('native_capture_bulk_changed')
        self.timed('bulk_restage', restage)

    def one_step(self):
        """One-step online backup when the pinned native helper offers it (public Hermes may not yet);
        otherwise the native incremental default, still bounded by the hold."""
        import inspect
        try:
            accepts = 'pages' in inspect.signature(self.native._safe_copy_db).parameters
        except (TypeError, ValueError):
            accepts = False
        return {'pages': -1} if accepts else {}

    def state_identity(self):
        info = (self.home / 'state.db').lstat()
        if not stat.S_ISREG(info.st_mode):
            raise RuntimeError('native_capture_invalid_state')
        return info.st_dev, info.st_ino

    def pin_state(self, path):
        # Child only. BEGIN alone is deferred and does NOT establish a snapshot.
        if self.state_identity() != self.state_id:
            raise RuntimeError('native_capture_file_set_changed')
        db = sqlite3.connect(path.absolute().as_uri() + '?mode=ro', uri=True, timeout=.5)
        try:
            db.execute('BEGIN')
            db.execute('SELECT rootpage FROM sqlite_schema LIMIT 1').fetchone()
            if db.execute('PRAGMA journal_mode').fetchone() != ('wal',):
                return False  # never retain a rollback-journal reader across release
            if self.state_identity() != self.state_id or not db.in_transaction:
                raise RuntimeError('native_capture_invalid_state')
            self.state_bytes = (db.execute('PRAGMA page_count').fetchone()[0] *
                                db.execute('PRAGMA page_size').fetchone()[0])
            if not 0 < self.state_bytes <= STATE_MAX_BYTES:
                raise RuntimeError('native_capture_state_size')
            # Child only. Bound a stalled parent or SQLite C call even if
            # Python cannot run a progress callback. Never extend the lease.
            signal.signal(signal.SIGALRM, signal.SIG_DFL)
            signal.alarm(STATE_SECONDS)
            self.reader = db
            return True
        finally:
            if self.reader is None:
                db.close()

    def materialize(self):
        # Still in the child. Never reopen the source after release, even on
        # BUSY, a missing pin or a partial copy. All failures discard this workdir.
        if not hasattr(self, 'state_bytes'):
            return None  # native rollback-journal copy already complete
        dest = self.dbroot.absolute() / 'state.db'
        with closing(self.reader) as source:
            if not source.in_transaction or self.state_identity() != self.state_id:
                raise RuntimeError('native_capture_invalid_state')
            if shutil.disk_usage(self.dbroot).free < self.state_bytes:
                raise RuntimeError('native_capture_state_space')
            flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
            with os.fdopen(os.open(dest, flags, 0o600), 'wb') as f:
                created = os.fstat(f.fileno())
            with closing(sqlite3.connect(dest.as_uri() + '?mode=rw', uri=True, timeout=0)) as target:
                source.backup(target, pages=-1)
            if not source.in_transaction or self.state_identity() != self.state_id:
                raise RuntimeError('native_capture_invalid_state')
        before = self.stamp(dest)
        if before[:3] != (created.st_dev, created.st_ino, self.state_bytes):
            raise RuntimeError('native_capture_incomplete')
        # Validate the standalone image without consulting any sidecar.
        with closing(sqlite3.connect(dest.as_uri() + '?mode=ro&immutable=1', uri=True)) as check:
            if check.execute('PRAGMA quick_check(1)').fetchone() != ('ok',):
                raise RuntimeError('native_capture_incomplete')
        return before

    def __call__(self, args):
        # No walk, ZIP, hashing, imports or directory creation in this step.
        for p in sorted(self.dbs, key=lambda p: (0 if p == self.store else
                                                    1 if p == self.home / 'state.db' else 2, str(p))):
            rel = self.dbs[p]
            phase = ('intake_sqlite' if p == self.store else
                     'state_sqlite' if rel == Path('state.db') else 'other_sqlite')
            began = time.monotonic()
            self.metrics['active_sqlite_phase'] = {'intake_sqlite': 1, 'state_sqlite': 2, 'other_sqlite': 3}[phase]
            self.metrics['active_sqlite_started_monotonic'] = began
            partial = self.progress.with_suffix('.partial')
            partial.write_text(json.dumps(self.metrics))
            partial.replace(self.progress)
            try:
                if phase == 'state_sqlite' and self.pin_state(p):
                    continue
                if not self.native._safe_copy_db(p, self.dbroot / rel, timeout_seconds=.5, **self.copy_kwargs):
                    return False
            finally:
                self.metrics[phase + '_seconds'] = self.metrics.get(phase + '_seconds', 0) + time.monotonic() - began
                self.metrics.pop('active_sqlite_started_monotonic', None)
                self.metrics.pop('active_sqlite_phase', None)
                partial = self.progress.with_suffix('.partial')
                partial.write_text(json.dumps(self.metrics))
                partial.replace(self.progress)
        return True

    def verify(self):
        # Seal the frontier with one stat-only pass, immediately after release.
        if self.stable_files(self.entries()) != self.stable_files(self.files):
            raise RuntimeError('native_capture_file_set_changed')
        for p, before in self.stable_files(self.stamps).items():
            if self.stamp(p) != before:
                raise RuntimeError('native_capture_bulk_changed')
            self.check_bulk_db(p)

    def finish(self):
        self.metrics.update(json.loads(self.progress.read_text()))
        def verify_hashes():
            for p, before in self.stable_files(self.stamps).items():
                try:
                    with p.open('rb') as stream:
                        digest = hashlib.file_digest(stream, 'sha256').digest()
                    unchanged = self.stamp(p) == before
                except FileNotFoundError:
                    continue  # after the sealed frontier
                if unchanged and digest != self.hashes[p]:
                    raise RuntimeError('native_capture_bulk_changed')
        self.timed('bulk_verify', verify_hashes)
        def assemble():
            with zipfile.ZipFile(self.archive, 'w', zipfile.ZIP_DEFLATED, strict_timestamps=False) as z:
                for p, staged in self.staged.items():
                    with zipfile.ZipFile(staged) as source:
                        info = source.infolist()[0]
                        with source.open(info) as src, z.open(info, 'w') as dst:
                            shutil.copyfileobj(src, dst, 1024 * 1024)
                for rel in self.dbs.values():
                    path = self.dbroot / rel
                    pinned = rel == Path('state.db') and self.state_stamp is not None
                    if pinned and self.stamp(path) != self.state_stamp:
                        raise RuntimeError('native_capture_invalid_state')
                    self.native._write_zip_file(z, path, str(rel))
                    if pinned and self.stamp(path) != self.state_stamp:
                        raise RuntimeError('native_capture_invalid_state')
        self.metrics['skipped_files'] = self.skipped_files
        self.timed('archive', assemble)



class PreparedWorker:
    def __init__(self, work, run_backup):
        self.work, self.run_backup, self.pid = work, run_backup, None
        self.go, self.done = work / 'go', work / 'done'
        self.archive, self.report = work / 'capture.zip', work / 'capture.json'
        self.death_write = self.reply = None

    def start(self):
        if hasattr(self.run_backup, 'prepare'):
            self.run_backup.prepare(self.archive)
        os.mkfifo(self.go, 0o600)
        os.mkfifo(self.done, 0o600)
        work_id = self.work.lstat()
        ready, ready_write = os.pipe()
        death_read, self.death_write = os.pipe()
        try:
            self.pid = os.fork()  # separate preloaded backup helper, never the gateway
        except BaseException:
            os.close(ready); os.close(ready_write)
            os.close(death_read); os.close(self.death_write)
            self.death_write = None
            raise
        if self.pid == 0:
            os.close(ready)
            os.close(self.death_write)
            released = threading.Event()
            def parent_watch():
                # The one release byte unblocks materialization. EOF still
                # terminates an orphan during either phase, including backup().
                if os.read(death_read, 1) == b'1':
                    released.set()
                    os.read(death_read, 1)
                with suppress(OSError):
                    if self.work.name.startswith('.held-backup-') and os.path.samestat(work_id, self.work.lstat()):
                        shutil.rmtree(self.work, ignore_errors=True)
                os._exit(1)
            ok = False
            try:
                threading.Thread(target=parent_watch, daemon=True).start()
                fd = os.open(self.go, os.O_RDWR)
                with os.fdopen(fd, 'rb', buffering=0) as start:
                    os.write(ready_write, b'1')
                    if start.readline() != b'go\n':
                        os._exit(1)
                began = time.monotonic()
                # Native diagnostics may include private filenames. Only the
                # parent's bounded, content-free receipt leaves this helper.
                try:
                    with open(os.devnull, 'w') as quiet, redirect_stdout(quiet), redirect_stderr(quiet):
                        ok = self.run_backup(backup_args(self.archive)) is True
                except BaseException:
                    ok = False  # signal a known native failure promptly, not after lease expiry
                self.report.write_text(json.dumps({'ok': ok, 'capture_seconds': time.monotonic() - began, 'started_monotonic': began}))
                with self.done.open('w') as finished:
                    finished.write('ok\n' if ok else 'failed\n')
                if ok and hasattr(self.run_backup, 'materialize'):
                    ok = False
                    released.wait()
                    with open(os.devnull, 'w') as quiet, redirect_stdout(quiet), redirect_stderr(quiet):
                        stamp = self.run_backup.materialize()
                    os.write(ready_write, json.dumps(stamp).encode())
                    ok = True
            except BaseException:
                pass  # native hold aborts the relay; parent always kills/reaps us
            os._exit(0 if ok else 1)
        os.close(death_read)
        os.close(ready_write)
        self.reply = ready
        readable, _, _ = select.select([ready], [], [], 60)
        if not readable or os.read(ready, 1) != b'1':
            raise RuntimeError('native_backup_worker_not_ready')

    def refresh(self):
        if hasattr(self.run_backup, 'refresh'):
            self.run_backup.refresh()

    def relay(self):
        # Only this tiny shell is exec'd inside native _hold_command. No Python,
        # Hermes imports, discarded backup or second capture is inside the lease.
        return ['/bin/sh', '-c', 'printf "go\\n" > ' + shlex.quote(str(self.go)) +
                ' && IFS= read -r status < ' + shlex.quote(str(self.done)) + ' && [ "$status" = ok ]']

    def result(self):
        return json.loads(self.report.read_text())

    def verify(self):
        if hasattr(self.run_backup, 'verify'):
            self.run_backup.metrics.update(self.timings())
            self.run_backup.timed('bulk_stat', self.run_backup.verify)

    def finish(self):
        if hasattr(self.run_backup, 'materialize'):
            # Only after the bulk seal and both strict duration checks. The
            # private pipe, not a file in staging, proves child completion.
            began = time.monotonic()
            os.write(self.death_write, b'1')
            readable, _, _ = select.select([self.reply], [], [], STATE_SECONDS)
            reply = os.read(self.reply, 512) if readable else b''
            if not reply:
                raise RuntimeError('native_capture_incomplete')
            stamp = json.loads(reply)
            if stamp is not None:
                self.run_backup.state_stamp = tuple(stamp)
                self.run_backup.metrics['state_materialize_seconds'] = time.monotonic() - began
        if hasattr(self.run_backup, 'finish'):
            self.run_backup.finish()

    def timings(self):
        path = self.work / 'phases.json'
        result = json.loads(path.read_text()) if path.is_file() else {}
        if hasattr(self.run_backup, 'metrics') and 'bulk_restage_seconds' in self.run_backup.metrics:
            result['bulk_restage_seconds'] = self.run_backup.metrics['bulk_restage_seconds']
        started = result.pop('active_sqlite_started_monotonic', None)
        if started is not None:
            result['active_sqlite_seconds'] = time.monotonic() - started
        return result

    def close(self):
        if self.pid is not None:
            # Only this owner reaps the child: its unreaped PID cannot be reused.
            # Kill also covers a worker blocked after lease refusal/expiry.
            try:
                os.kill(self.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            while True:
                try:
                    os.waitpid(self.pid, 0)
                    break
                except InterruptedError:
                    continue
            self.pid = None
        if self.reply is not None:
            os.close(self.reply)
            self.reply = None
        if self.death_write is not None:
            os.close(self.death_write)
            self.death_write = None
        if hasattr(self.run_backup, 'close'):
            self.run_backup.close()


def capture(store, output, run_backup, hold_command, *, worker_factory=PreparedWorker,
            clock=time.monotonic, metrics=None, deadline=None):
    output = Path(output)
    if output.exists() or output.is_symlink():
        raise FileExistsError('native_capture_destination_exists')
    metrics = {} if metrics is None else metrics
    # Same filesystem as final output; outside HERMES_HOME. Incomplete captures
    # disappear with this private directory and never become a restore generation.
    with tempfile.TemporaryDirectory(prefix='.held-backup-', dir=output.parent) as directory:
        worker = worker_factory(Path(directory), run_backup)
        closed = False
        try:
            prepared = clock()
            worker.start()
            metrics['prepared_worker_seconds'] = clock() - prepared
            if hasattr(worker, 'refresh'):
                worker.refresh()
            if deadline:
                deadline(COLD_SECONDS)
            held_output = io.StringIO()
            requested = clock()
            with redirect_stdout(held_output):
                # Native API is unmodified, including its <=2s cap and expiry
                # race. Its --exec child only signals this already-ready worker.
                original_spawn = asyncio.create_subprocess_exec
                async def timed_spawn(*args, **kwargs):
                    began = clock()
                    try:
                        return await original_spawn(*args, **kwargs)
                    finally:
                        metrics['relay_spawn_seconds'] = clock() - began
                try:
                    asyncio.create_subprocess_exec = timed_spawn
                    asyncio.run(hold_command(store, worker.relay()))
                finally:
                    asyncio.create_subprocess_exec = original_spawn
                    metrics['hold_call_seconds'] = clock() - requested
            if hasattr(worker, 'verify'):
                worker.verify()
            if deadline:
                deadline(BULK_SECONDS)
            held = json.loads(held_output.getvalue().splitlines()[-1])
            metrics['hold_seconds'] = duration(held.get('hold_seconds'))
            result = worker.result()
            if 'started_monotonic' in result:
                metrics['request_to_worker_seconds'] = max(0, result['started_monotonic'] - requested)
            if result.get('ok') is not True:
                raise RuntimeError('native_capture_incomplete')
            metrics['capture_seconds'] = duration(result.get('capture_seconds'))
            if hasattr(worker, 'finish'):
                worker.finish()
            if not worker.archive.is_file() or worker.archive.is_symlink():
                raise RuntimeError('native_capture_incomplete')
            if hasattr(worker, 'timings'):
                metrics.update(worker.timings())
            worker.close()  # reap BEFORE promotion, not just on the error path
            closed = True
            # Integrity checks are after native release, never added to its lease.
            with zipfile.ZipFile(worker.archive) as archive:
                if archive.testzip() is not None:
                    raise RuntimeError('native_capture_incomplete')
            os.link(worker.archive, output)  # exclusive; never overwrite a prior generation
            return {**metrics, 'native_success': True, 'method': 'prepared-native-api-native-hold'}
        finally:
            if not closed:
                worker.close()
            if hasattr(worker, 'report') and worker.report.is_file():
                with suppress(ValueError, OSError):
                    metrics['capture_seconds'] = worker.result().get('capture_seconds', 0)
            if hasattr(worker, 'timings'):
                metrics.update(worker.timings())


def load_native():
    from hermes_cli import backup
    from hermes_cli.matrix_intake import _hold_command
    # Store is bound by native_capture below, before preparation.
    return backup, _hold_command


def native_capture(store, output, *, loader=load_native, worker_factory=PreparedWorker, clock=time.monotonic, metrics=None, home=None, deadline=None):
    importing = clock()
    run_backup, hold_command = loader()  # BEFORE the worker and BEFORE requesting the hold
    metrics = {} if metrics is None else metrics
    metrics['import_seconds'] = clock() - importing
    if hasattr(run_backup, '_iter_backup_files'):
        run_backup = NativeSnapshot(home if home is not None else Path(os.environ['HERMES_HOME']).absolute(),
                                    store, run_backup, deadline=deadline)
    return capture(store, output, run_backup, hold_command, worker_factory=worker_factory, clock=clock, metrics=metrics, deadline=deadline)


def capture_with_retry(store, output, *, metrics, home, capture_fn=native_capture,
                       sleep=time.sleep, jitter=random.uniform, deadline=None, clock=time.monotonic):
    retryable = {'native_capture_bulk_changed', 'native_capture_file_set_changed',
                 'native_capture_over_budget', 'Snapshot hold expired; discard generation',
                 'Intake batch pending; snapshot refused', 'Snapshot command failed; discard generation'}
    began = clock()
    def bounded_deadline(seconds):
        remaining = RETRY_SECONDS - (clock() - began)
        if remaining <= 0:
            raise TimeoutError('native_capture_retry_timeout')
        if deadline:
            deadline(max(1, math.ceil(min(seconds, remaining))))
    for attempt in range(1, 4):
        metrics.clear()
        metrics['attempt_count'] = attempt
        bounded_deadline(COLD_SECONDS)
        try:
            return capture_fn(store, output, metrics=metrics, home=home, deadline=bounded_deadline)
        except (RuntimeError, TimeoutError, FileNotFoundError) as error:
            if (attempt == 3 or clock() - began >= RETRY_SECONDS
                    or (not isinstance(error, FileNotFoundError)
                        and not (isinstance(error, TimeoutError) and not str(error))
                        and str(error) not in retryable)):
                raise
            sleep(jitter(.05, .25))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--apply', action='store_true')
    mode.add_argument('--dry-run', action='store_true')
    parser.add_argument('--store', required=True)
    parser.add_argument('--output', required=True)
    args = parser.parse_args()
    if args.dry_run:
        print(json.dumps({'profile_only': True, 'keep': 0, 'max_hold_seconds': 2,
                          'prepared_before_hold': True, 'warmup': False}))
        return 0
    home = Path(os.environ['HERMES_HOME']).absolute()
    store, output = Path(args.store).absolute(), Path(args.output).absolute()
    if (store.parent != home / 'platforms/matrix/store' or not store.is_file()
            or output.is_relative_to(home) or not output.parent.is_dir()):
        raise ValueError('native_capture_binding_invalid')
    os.umask(0o077)
    def interrupted(*_):
        raise InterruptedError('native_capture_interrupted')
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGINT, interrupted)
    signal.signal(signal.SIGALRM, interrupted)
    signal.alarm(COLD_SECONDS)  # imports/readiness; bulk phases have their own budget
    metrics = {}
    try:
        print(json.dumps(capture_with_retry(str(store), output, metrics=metrics, home=home, deadline=signal.alarm)), flush=True)
        return 0
    except BaseException as error:
        failure = {**metrics, 'native_success': False, 'discarded': True, 'exception': type(error).__name__}
        if str(error) in ('Snapshot hold expired; discard generation', 'Intake batch pending; snapshot refused',
                          'Snapshot command failed; discard generation'):
            failure['native_reason'] = str(error)  # native static messages only
        print(json.dumps(failure), file=sys.stderr)
        return 1
    finally:
        signal.alarm(0)


if __name__ == '__main__':
    raise SystemExit(main())
