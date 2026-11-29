"""Own a single business child and verify readiness over its private pipes."""

import os
import queue
import subprocess
import threading
import time
from pathlib import Path


def exclusive_lock(path, *, timeout=0):
    fd = os.open(path, os.O_CREAT | os.O_RDWR, 0o600)
    file = os.fdopen(fd, "r+b")
    deadline = time.monotonic() + timeout
    try:
        while True:
            try:
                if os.name == "nt":
                    import msvcrt

                    if not file.read(1):
                        file.write(b"0")
                        file.flush()
                    file.seek(0)
                    msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
                else:
                    import fcntl

                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return file
            except OSError:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.05)
    except BaseException:
        file.close()
        raise


class BusinessProcess:
    def __init__(self, source, sha, settings, lock, log):
        self.sha = sha
        self.serving = False
        self.messages = queue.Queue()
        with log.open("ab") as stream:
            self.process = subprocess.Popen(
                [
                    str(source.python(sha)),
                    "-IB",
                    str(Path(__file__).with_name("update_child.py")),
                    str(source.checkout(sha)),
                    sha,
                    str(lock),
                ],
                cwd=source.root,
                env={**source.env, **settings},
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=stream,
            )
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()

    def _read(self):
        with self.process.stdout as stream:
            for line in stream:
                self.messages.put(line.rstrip(b"\r\n"))
        self.messages.put(None)

    def expect(self, state):
        expected = f"{state} {self.sha} {self.process.pid}".encode("ascii")
        try:
            message = self.messages.get(timeout=25)
        except queue.Empty:
            raise OSError("Business readiness timed out") from None
        if message != expected or self.process.poll() is not None:
            raise OSError("Business readiness failed")

    def release(self):
        self.process.stdin.write(b"G")
        self.process.stdin.flush()
        self.expect("serving")
        self.serving = True

    def close(self):
        self.serving = False
        try:
            self.process.stdin.close()
        except BrokenPipeError:
            pass
        try:
            self.process.wait(timeout=25)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait(timeout=5)
        self.reader.join(timeout=2)

    @property
    def running(self):
        return self.serving and self.process.poll() is None
