"""Idempotent encrypted owner filesystem and finite native systemd budget.

Uses cryptsetup/ext4 just as the S1 installer does. Initialization is recoverable:
only this module's exclusively created image can be formatted; an existing LUKS
header or ext4 filesystem is reused. Keys must be escrowed in KMS-backed SSM before formatting or use.
"""
import fcntl
import json
import os
from pathlib import Path
import stat


class OwnerProtectionUnavailable(ValueError):
    pass


def private_directory(path, uid=0):
    path = Path(path)
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    for part in (path, *path.parents):
        info = part.lstat()
        if part.is_symlink() or info.st_uid not in {0, uid} or info.st_mode & 0o022:
            raise ValueError('trusted_storage_required')
    return path


def write_once(path, data, mode=0o600, uid=0):
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode)
    except FileExistsError:
        info = path.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != uid or info.st_nlink != 1
                or stat.S_IMODE(info.st_mode) != mode or path.read_bytes() != data):
            raise ValueError('storage_configuration_conflict')
        return
    with os.fdopen(fd, 'wb') as stream:
        stream.write(data)
        stream.flush()
        os.fchmod(stream.fileno(), mode)
        os.fsync(stream.fileno())
    directory_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)


class OwnerStorage:
    def __init__(self, runner, directory='/var/lib/atum/owner-volumes', units='/etc/systemd/system',
                 *, volume_bytes=20_000_000_000, ismount=os.path.ismount, uid=0, custody=None):
        self.runner, self.directory, self.units = runner, Path(directory), Path(units)
        self.volume_bytes, self.ismount, self.uid = volume_bytes, ismount, uid
        self.custody = custody

    def run(self, *argv):
        return self.runner.run(list(argv))

    def __call__(self, owner, root, *, agent_count=1):
        from activation_ports import canonical_uuid, absolute
        canonical_uuid(owner)
        root = absolute(root, 'owner_root_absolute_required')
        directory = private_directory(self.directory / owner, self.uid)
        lock = os.open(directory / 'lock', os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        with os.fdopen(lock, 'a') as stream:
            fcntl.flock(stream, fcntl.LOCK_EX)
            write_once(directory / 'config.json', json.dumps({'root': str(root), 'bytes': self.volume_bytes}, sort_keys=True).encode(), uid=self.uid)
            # An existing dynamic mount is still checked against remote custody.
            if self.ismount(root) and not (directory / 'disk.luks').exists():
                raise ValueError('unknown_owner_mount_refused')
            self.ensure_key(owner, directory)
            # Operator-mounted owners are excluded by the activation factory.
            if not self.ismount(root):
                self.mount(owner, root, directory)
            unit = self.units / f'atum-{owner}.slice'
            private_directory(self.units, self.uid)
            # Persistent property drop-ins supersede legacy unit limits.
            if unit.exists() or unit.is_symlink():
                info = unit.lstat()
                if (not stat.S_ISREG(info.st_mode) or info.st_uid != self.uid or
                        info.st_nlink != 1 or stat.S_IMODE(info.st_mode) != 0o644):
                    raise ValueError('storage_configuration_conflict')
            else:
                write_once(unit, b'[Slice]\n', 0o644, self.uid)
            from owner_slice import configure_slice
            configure_slice(owner, agent_count, lambda argv: self.runner.run(argv))
            self.run('systemctl', 'daemon-reload')
            self.run('systemctl', 'start', unit.name)

    def probe(self, target):
        result = self.runner.run(["blkid", "-p", "-s", "TYPE", "-o", "value", str(target)], check=False)
        if result.returncode not in (0, 2):
            raise ValueError("volume_probe_unavailable")
        return result.stdout.decode().strip()

    def ensure_key(self, owner, directory):
        if self.custody is None:
            raise ValueError('owner_key_escrow_required')
        key = directory / 'key'
        # Publish/recover the remote winner before creating any image. Existing
        # images without escrow require explicit operator recovery, never rekey.
        local = None
        if key.exists():
            info = key.lstat()
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != self.uid or
                    info.st_mode & 0o077 or info.st_nlink != 1 or info.st_size != 32):
                raise ValueError('trusted_volume_key_required')
            local = key.read_bytes()
        # A local key or allocation intent is written only after escrow succeeds.
        # If the image disappears, neither is permission to recreate revoked custody.
        has_volume_history = local is not None or any(
            (directory / name).exists() for name in ('allocation', 'disk.luks'))
        value = self.custody.ensure(owner, local=local, allow_create=not has_volume_history)
        try:
            write_once(key, bytes(value), uid=self.uid)
        finally:
            value[:] = b'\0' * len(value)

    def mount(self, owner, root, directory):
        key, image = directory / 'key', directory / 'disk.luks'
        if not image.exists():
            free = os.statvfs(directory)
            if free.f_bavail * free.f_frsize < self.volume_bytes + 9_000_000_000:
                raise ValueError('owner_volume_capacity')
            # Publish allocation intent before creation; a partial allocation is safe to retry.
            write_once(directory / 'allocation', b'atum-owner-volume-v1', uid=self.uid)
            fd = os.open(image, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
            os.close(fd)
        info = image.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != self.uid or info.st_mode & 0o077 or info.st_nlink != 1):
            raise ValueError('trusted_volume_image_required')
        if not (directory / 'allocation').exists():
            raise ValueError('unknown_volume_refused')
        # fallocate preserves existing bytes, including an already initialized filesystem.
        self.run('fallocate', '-l', str(self.volume_bytes + 16_777_216), str(image))
        header = self.probe(image)
        if not header:
            if (directory / 'luks-ready').exists():
                raise ValueError('owner_volume_header_lost')
            self.run('cryptsetup', 'luksFormat', '--type', 'luks2', '--batch-mode', '--key-file', str(key), str(image))
        elif header != 'crypto_LUKS':
            raise ValueError('unknown_volume_format')
        write_once(directory / 'luks-ready', b'1', uid=self.uid)
        device = Path('/dev/mapper') / ('atum-owner-' + owner)
        if not device.exists():
            self.run('cryptsetup', 'open', '--key-file', str(key), str(image), device.name)
        filesystem = self.probe(device)
        if not filesystem:
            if (directory / 'filesystem-ready').exists():
                raise ValueError('owner_filesystem_lost')
            self.run('mkfs.ext4', '-m', '0', '-N', '262144', str(device))
        elif filesystem != 'ext4':
            raise ValueError('unknown_owner_filesystem')
        write_once(directory / 'filesystem-ready', b'1', uid=self.uid)
        private_directory(root, self.uid)
        if any(root.iterdir()):
            raise ValueError('nonempty_mountpoint_refused')
        self.run('mount', '-o', 'nodev,nosuid', str(device), str(root))
        if not self.ismount(root):
            raise ValueError('owner_volume_not_mounted')
