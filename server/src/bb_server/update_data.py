"""Offline business snapshots. Management data and Tunnel files are outside this set."""

import shutil
from pathlib import Path
from tempfile import TemporaryDirectory

from bb_server.backup import backup
from bb_server.federation_store import FederationStore


def _sidecars(database):
    return tuple(
        database.with_name(database.name + suffix)
        for suffix in ("-journal", "-wal", "-shm")
    )


class BusinessData:
    def __init__(self, database, avatars, media):
        self.database = database
        self.federation = FederationStore(database).path
        self.sidecars = (*_sidecars(database), *_sidecars(self.federation))
        self.files = {"avatars": avatars, "media": media}

    def snapshot(self, directory):
        directory.mkdir(mode=0o700)
        backup(self.database, directory / "business.db")
        federation_snapshot = directory / "federation"
        federation_snapshot.mkdir(mode=0o700)
        if self.federation.exists():
            backup(self.federation, federation_snapshot / "state.db")
        for name, path in self.files.items():
            if path.exists():
                shutil.copytree(path, directory / name, symlinks=True)

    def restore(self, directory):
        # This runs with both versions stopped. Repeat from the immutable snapshot
        # after an interruption, before either version can write again.
        self._restore_database(directory / "business.db", self.database)
        federation_snapshot = directory / "federation"
        if federation_snapshot.is_dir():
            source = federation_snapshot / "state.db"
            if source.exists():
                self._restore_database(source, self.federation)
            else:
                for path in (*_sidecars(self.federation), self.federation):
                    path.unlink(missing_ok=True)
        for name, path in self.files.items():
            if path.is_symlink() or path.is_file():
                path.unlink()
            elif path.exists():
                shutil.rmtree(path)
            if (directory / name).exists():
                shutil.copytree(directory / name, path, symlinks=True)

    def _restore_database(self, source, target):
        with TemporaryDirectory(dir=target.parent, prefix=".bb-db-restore-") as staging:
            restored = Path(staging) / "business.db"
            backup(source, restored)
            # Sidecars belong to the failed database and must not reach the replacement.
            for sidecar in _sidecars(target):
                sidecar.unlink(missing_ok=True)
            restored.replace(target)
