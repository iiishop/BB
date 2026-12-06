"""Supervise one opted-in business listener and apply manually confirmed updates."""

import ipaddress
import json
import logging
import os
import shutil
import sqlite3
import subprocess
import threading
import time
from contextlib import ExitStack, contextmanager
from itertools import combinations
from pathlib import Path
from uuid import uuid4

from bb_auth_contract import ContractError
from bb_auth_contract.admin import CurrentUpdate, UpdateCheck, UpdatePlan

from bb_server.storage import connection
from bb_server.update_data import BusinessData
from bb_server.update_process import BusinessProcess, exclusive_lock
from bb_server.update_source import SHA_PATTERN, MainSource
from bb_server.update_store import UpdateStore

logger = logging.getLogger(__name__)
PENDING = ("queued", "deploying", "recovery_required")
FAILURES = (OSError, ValueError, sqlite3.Error, subprocess.SubprocessError)
PATHS = ("BB_DATABASE_PATH", "BB_AVATAR_DIRECTORY", "BB_MEDIA_DIRECTORY")


class UpdateRuntime:
    @classmethod
    def configured(cls, admin_db):
        directory = os.environ.get("BB_UPDATE_DIRECTORY")
        if not directory:
            return None
        settings = {name: os.environ[name] for name in (*PATHS, "BB_HOST", "BB_PORT")}
        settings["BB_SESSION_MAINTENANCE_SECONDS"] = os.environ.get(
            "BB_SESSION_MAINTENANCE_SECONDS", "5"
        )
        return cls(
            admin_db, Path(directory), settings, os.environ.get("BB_UPDATE_INITIAL_SHA")
        )

    def __init__(self, admin_db, root, settings, initial_sha, *, source=None):
        self.root = root.resolve()
        self.settings = {
            **settings,
            "BB_VOICE_ADMIN_DATABASE_PATH": str(admin_db.resolve()),
        }
        database, avatars, media = (Path(settings[name]).resolve() for name in PATHS)
        self.data = BusinessData(database, avatars, media)
        locations = (
            admin_db.resolve(),
            self.root,
            database,
            avatars,
            media,
            self.data.federation,
            *self.data.sidecars,
        )
        if any(
            a.is_relative_to(b) or b.is_relative_to(a)
            for a, b in combinations(locations, 2)
        ):
            raise ValueError(
                "Managed source, database and asset locations must be distinct"
            )
        if any(
            path.is_relative_to(
                database.with_name(database.name + ".public-challenges")
            )
            for path in (self.root, avatars, media)
        ):
            raise ValueError(
                "Managed paths must be outside the instance challenge directory"
            )
        if database.exists() and admin_db.exists() and database.samefile(admin_db):
            raise ValueError("Management and business databases must be separate")
        for name, path in zip(PATHS, (database, avatars, media), strict=True):
            self.settings[name] = str(path)
        self.settings["BB_HOST"] = str(ipaddress.ip_address(settings["BB_HOST"]))
        if not 1 <= int(settings["BB_PORT"]) <= 65535:
            raise ValueError("Invalid managed business port")
        self.source = source or MainSource(self.root)
        self.store = UpdateStore(admin_db)
        self.child_lock = database.with_name(database.name + ".bb-business-lock")
        self.service_lock = database.with_name(database.name + ".bb-updater-lock")
        self.initial_sha = initial_sha
        self.plan = None
        self.child = None
        self.business_access = threading.Condition()
        self.business_requests = 0
        self.business_draining = False
        self.lock = threading.Lock()
        self.wake = threading.Event()
        self.stop = threading.Event()
        self.worker = None
        self.ownership = ExitStack()

    def start(self):
        self.root.mkdir(mode=0o700, parents=True, exist_ok=True)
        if os.name != "nt" and (
            self.root.stat().st_mode & 0o077 or self.root.stat().st_uid != os.getuid()
        ):
            raise ValueError(
                "Update directory must be private and owned by the current user"
            )
        try:
            self.ownership.enter_context(exclusive_lock(self.root / "supervisor.lock"))
            self.service_lock.parent.mkdir(parents=True, exist_ok=True)
            self.ownership.enter_context(exclusive_lock(self.service_lock))
            self.store.start(
                json.dumps({"root": str(self.root), **self.settings}, sort_keys=True)
            )
            self.worker = threading.Thread(target=self._loop, name="bb-update")
            self.worker.start()
        except BaseException:
            self.ownership.close()
            raise

    def close(self):
        self.stop.set()
        self.wake.set()
        try:
            self.worker.join()
            self._stop_child()
        finally:
            self.ownership.close()

    def running_sha(self):
        child = self.child
        return child.sha if child and child.running else None

    @contextmanager
    def live_business(self):
        with self.business_access:
            if self.business_draining or self.running_sha() is None:
                raise ContractError(
                    503, "business_unavailable", "业务服务正在重启或尚未恢复"
                )
            self.business_requests += 1
        try:
            yield
        finally:
            with self.business_access:
                self.business_requests -= 1
                if self.business_requests == 0:
                    self.business_access.notify_all()

    def current(self):
        task = self.store.wire(self.store.current())
        return CurrentUpdate(running_sha=self.running_sha(), task=task)

    def check(self):
        with self.lock:
            self.plan = None
            sha = self.running_sha()
            if (task := self.store.current()) and task["state"] in PENDING:
                return UpdateCheck(
                    state="update_in_progress",
                    running_sha=sha,
                    main_sha=None,
                    plan=None,
                )
            state, remote = self._compare(sha)
            if state == "available":
                self.plan = UpdatePlan(
                    plan_id=uuid4(),
                    running_sha=sha,
                    target_sha=remote,
                    expires_at=time.time() + 300,
                )
            return UpdateCheck(
                state=state, running_sha=sha, main_sha=remote, plan=self.plan
            )

    def _compare(self, sha):
        if sha is None:
            return "version_unknown", None
        try:
            if state := self.source.checkout_status(sha):
                return state, None
        except FAILURES:
            return "version_unknown", None
        try:
            remote = self.source.fetch()
        except FAILURES:
            return "remote_unreachable", None
        if sha == remote:
            return "up_to_date", remote
        try:
            return (
                "available" if self.source.ancestor(sha, remote) else "local_diverged"
            ), remote
        except FAILURES:
            return "version_unknown", remote

    def admit(self, body, authorize):
        with self.lock, connection(self.store.path, write=True) as db:
            authorize(db)
            previous = self.store.task(db, body.plan_id)
            if previous:
                if previous["target_sha"] != body.target_sha:
                    raise ContractError(
                        409, "update_plan_stale", "更新目标与已确认计划不一致"
                    )
                return self.store.wire(previous)
            latest = self.store.task(db)
            if latest and latest["state"] in PENDING:
                raise ContractError(409, "update_in_progress", "已存在更新或待恢复任务")
            plan = self.plan
            if (
                plan is None
                or plan.plan_id != body.plan_id
                or plan.target_sha != body.target_sha
                or plan.expires_at <= time.time()
                or plan.running_sha != self.running_sha()
            ):
                raise ContractError(
                    409, "update_plan_stale", "请重新检查并确认更新目标"
                )
            db.execute(
                "INSERT INTO bb_update_tasks (plan_id,from_sha,target_sha,state,phase) "
                "VALUES (?, ?, ?, 'queued', 'preparing')",
                (str(plan.plan_id), plan.running_sha, plan.target_sha),
            )
            task = self.store.wire(self.store.task(db, plan.plan_id))
        self.wake.set()
        return task

    def _loop(self):
        try:
            self._boot()
        except FAILURES:
            logger.error("Managed BB cold startup requires recovery")
        while not self.stop.is_set():
            self.wake.wait()
            self.wake.clear()
            if self.stop.is_set():
                break
            try:
                task = self.store.current()
                if task and task["state"] == "queued":
                    self._deploy(task)
            except FAILURES:
                # The on-disk phase controls recovery if a transition's result is unknown.
                logger.error("Managed BB update interrupted; attempting recovery")
                try:
                    self._stop_child()
                    self._boot()
                except FAILURES:
                    logger.error("Managed BB update requires cold recovery")

    def _boot(self):
        self.source.start()
        self.child_lock.parent.mkdir(parents=True, exist_ok=True)
        # After an admin crash, EOF stops the previous child before disk recovery.
        with exclusive_lock(self.child_lock, timeout=25):
            pass
        active = self.store.active()
        task = self.store.current()
        if not active:
            if not self.initial_sha or not SHA_PATTERN.fullmatch(self.initial_sha):
                raise ValueError("A pinned initial BB main SHA is required")
            remote = self.source.fetch()
            if not self.source.ancestor(self.initial_sha, remote):
                raise ValueError("Initial BB commit is outside main")
            self.source.prepare(self.initial_sha)
            self.store.set_initial(self.initial_sha)
            active = self.initial_sha
        if task and task["state"] in PENDING:
            phase = task["phase"]
            if phase == "backup_ready":
                self._rollback(task, task["issue_code"] or "interrupted")
            elif phase == "committed":
                self._complete_switch(task, "committed")
            elif phase == "old_committed":
                self._complete_switch(task, "old_committed", task["issue_code"])
            else:
                self._restart_old(task, task["issue_code"] or "interrupted")
        else:
            self._start_serving(active)

    def _spawn(self, sha):
        if self.source.checkout_status(sha):
            raise ValueError("Managed source has local changes")
        self.child = BusinessProcess(
            self.source,
            sha,
            self.settings,
            self.child_lock,
            self.root / "business.log",
        )
        self.child.expect("ready")

    def _start_serving(self, sha):
        try:
            self._spawn(sha)
            self.child.release()
        except FAILURES:
            self._stop_child()
            raise

    def _stop_child(self):
        if self.child:
            # Management profile and federation routes can access the same databases.
            # Drain those operations before stopping the child and taking its snapshot.
            with self.business_access:
                self.business_draining = True
                self.business_access.wait_for(lambda: self.business_requests == 0)
            try:
                self.child.close()
                self.child = None
            finally:
                with self.business_access:
                    self.business_draining = False

    def _deploy(self, task):
        before, target = task["from_sha"], task["target_sha"]
        self.store.advance(task, "deploying", "preparing")
        try:
            main = self.source.fetch()
        except FAILURES:
            self.store.advance(task, "failed", "finished", "source_unavailable")
            return
        try:
            if not self.source.ancestor(target, main) or not self.source.ancestor(
                before, target
            ):
                self.store.advance(task, "failed", "finished", "target_changed")
                return
            self.source.prepare(target)
            if self.running_sha() != before or self.source.checkout_status(before):
                raise ValueError("Running source changed")
        except FAILURES:
            self.store.advance(task, "failed", "finished", "preparation_failed")
            return
        try:
            self._stop_child()
            self.data.snapshot(self._backup(task))
        except FAILURES:
            self._restart_old(task, "backup_failed")
            return
        self.store.advance(task, "deploying", "backup_ready")
        try:
            self._spawn(target)
        except FAILURES:
            self._stop_child()
            self._rollback(task, "startup_failed")
            return
        # A started candidate rejects all traffic until this durable commit. Once
        # any client can write, recovery always restarts the target with its live data.
        self.store.advance(task, "deploying", "committed", active=target)
        self._complete_switch(task, "committed")

    def _complete_switch(self, task, phase, issue=None):
        old = phase == "old_committed"
        sha = task["from_sha"] if old else task["target_sha"]
        try:
            if self.child is None:
                self._start_serving(sha)
            else:
                self.child.release()
        except FAILURES:
            self._stop_child()
        self._publish_outcome(
            task, sha, phase, "rolled_back" if old else "succeeded", issue
        )

    def _restart_old(self, task, issue):
        try:
            if self.running_sha() != task["from_sha"]:
                self._stop_child()
                self._start_serving(task["from_sha"])
        except FAILURES:
            self._stop_child()
        self._publish_outcome(task, task["from_sha"], "preparing", "failed", issue)

    def _publish_outcome(self, task, sha, recovery_phase, outcome, issue):
        # Once traffic is released, retry only the management write while the
        # same process serves its live data. A failed COMMIT may already be durable.
        retrying = False
        while not self.stop.is_set():
            try:
                if retrying:
                    with connection(self.store.path) as db:
                        persisted = self.store.task(db, task["plan_id"])
                    if persisted["phase"] == "finished":
                        break
                if self.running_sha() != sha:
                    self.store.advance(
                        task, "recovery_required", recovery_phase, "recovery_failed"
                    )
                    return
                self.store.advance(task, outcome, "finished", issue)
                break
            except (OSError, sqlite3.Error):
                if not retrying:
                    logger.warning(
                        "Managed BB outcome write interrupted; retrying status"
                    )
                retrying = True
                self.stop.wait(1)
        else:
            return
        self._discard_backup(task)

    def _rollback(self, task, issue):
        try:
            self.data.restore(self._backup(task))
            self._spawn(task["from_sha"])
        except FAILURES:
            self._stop_child()
            self.store.advance(
                task, "recovery_required", "backup_ready", "recovery_failed"
            )
            return
        # Releasing the restored process must also be irreversible. A cold
        # restart must keep writes it accepted after rollback.
        self.store.advance(task, "deploying", "old_committed", issue)
        self._complete_switch(task, "old_committed", issue)

    def _backup(self, task):
        return self.root / f"rollback-{self.store.wire(task).plan_id}"

    def _discard_backup(self, task):
        directory = self._backup(task)
        try:
            if directory.exists():
                shutil.rmtree(directory)
        except OSError:
            logger.warning("Temporary BB update snapshot could not be removed")
