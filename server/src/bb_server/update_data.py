"""Offline business snapshots. Management data and Tunnel files are outside this set."""

import shutil
import sqlite3
from contextlib import closing

from bb_server.backup import backup


class BusinessData:
    def __init__(self, database, avatars, media):
        self.database = database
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
        snapshot = directory / "business.db"
        with (
            closing(sqlite3.connect(snapshot.as_uri() + "?mode=ro", uri=True)) as old,
            closing(sqlite3.connect(self.database)) as current,
        ):
            old.backup(current)
        for name, path in self.files.items():
            if path.is_symlink() or path.is_file():
                path.unlink()
            elif path.exists():
                shutil.rmtree(path)
            if (directory / name).exists():
                shutil.copytree(directory / name, path, symlinks=True)
