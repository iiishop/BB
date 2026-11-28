"""Offline business snapshots. Management data and Tunnel files are outside this set."""

import shutil
from pathlib import Path
from tempfile import TemporaryDirectory

from bb_server.backup import backup


class BusinessData:
    def __init__(self, database, avatars, media):
        self.database = database
        self.sidecars = tuple(
            database.with_name(database.name + suffix)
            for suffix in ("-journal", "-wal", "-shm")
        )
        self.files = {"avatars": avatars, "media": media}

    def snapshot(self, directory):
        directory.mkdir(mode=0o700)
        backup(self.database, directory / "business.db")
        for name, path in self.files.items():
            if path.exists():
                shutil.copytree(path, directory / name, symlinks=True)

    def restore(self, directory):
        # This runs with both versions stopped. Repeat from the immutable snapshot
        # after an interruption, before either version can write again.
        with TemporaryDirectory(
            dir=self.database.parent, prefix=".bb-db-restore-"
        ) as staging:
            restored = Path(staging) / "business.db"
            backup(directory / "business.db", restored)
            # Sidecars belong to the failed database and must not reach the replacement.
            for sidecar in self.sidecars:
                sidecar.unlink(missing_ok=True)
            restored.replace(self.database)
        for name, path in self.files.items():
            if path.is_symlink() or path.is_file():
                path.unlink()
            elif path.exists():
                shutil.rmtree(path)
            if (directory / name).exists():
                shutil.copytree(directory / name, path, symlinks=True)
