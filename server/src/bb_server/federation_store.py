"""Private instance state shared by the business and local management processes."""

import hashlib
import os
import stat
from pathlib import Path
from secrets import token_hex

from bb_auth_contract import ContractError
from bb_auth_contract.federation import (
    BindDomain,
    FederationBindingEvent,
    FederationBindingEvents,
    FederationStatus,
    InstanceBinding,
    InstanceIdentity,
    Invitation,
    Origin,
    instance_id,
)

_BINDING_EVENTS = """CREATE TABLE binding_event (
    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
    kind TEXT NOT NULL CHECK(kind IN ('peer_rebound','peer_identity_conflict')),
    recorded_at REAL NOT NULL,
    previous TEXT NOT NULL,
    observed TEXT NOT NULL,
    UNIQUE(kind,previous,observed)
)"""
_PAIR_REVOCATION = """CREATE TABLE revoked_pair (
    peer_id TEXT NOT NULL REFERENCES peer(instance_id),
    generation TEXT NOT NULL,
    pending INTEGER NOT NULL CHECK(pending IN (0,1)),
    retry_at REAL NOT NULL DEFAULT 0,
    PRIMARY KEY(peer_id,generation)
)"""


def ticket_generation(invite_id):
    return hashlib.sha256(
        ("BB pairing generation v1/" + invite_id).encode("ascii")
    ).hexdigest()


from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from bb_server.storage import connection

_SCHEMA = (
    """CREATE TABLE instance (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        private_key BLOB NOT NULL CHECK (length(private_key) = 32),
        domain TEXT,
        revision INTEGER NOT NULL DEFAULT 0
    )""",
    """CREATE TABLE peer (
        instance_id TEXT PRIMARY KEY,
        public_key TEXT NOT NULL,
        domain TEXT UNIQUE NOT NULL,
        revision INTEGER NOT NULL,
        announced_revision INTEGER NOT NULL,
        retry_at REAL NOT NULL DEFAULT 0
    )""",
    """CREATE TABLE invitation (
        invite_id TEXT PRIMARY KEY,
        recipient_id TEXT NOT NULL,
        issuer_revision INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        accepted INTEGER NOT NULL DEFAULT 0
    )""",
)


def conflict(code, message):
    return ContractError(409, code, message)


def binding_conflict():
    return conflict("binding_changed", "实例入口已变更，请读取最新状态后重试")


def wrong_identity():
    return conflict("instance_identity_mismatch", "实例身份或签名与预期不符")


def _binding(row):
    return InstanceBinding(
        identity=InstanceIdentity(
            instance_id=row["instance_id"], public_key=row["public_key"]
        ),
        domain=row["domain"],
        revision=row["revision"],
    )


def _write_event(db, kind, previous, observed, now):
    db.execute(
        """INSERT INTO binding_event(kind,recorded_at,previous,observed) VALUES (?,?,?,?)
           ON CONFLICT(kind,previous,observed) DO NOTHING""",
        (kind, now, previous.model_dump_json(), observed.model_dump_json()),
    )


class FederationStore:
    def __init__(self, database):
        database = Path(database).resolve()
        self.path = database.with_name(database.name + ".federation.db")

    def initialize(self):
        try:
            os.close(os.open(self.path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
        except FileExistsError:
            pass
        mode = self.path.lstat().st_mode
        if not stat.S_ISREG(mode) or (os.name == "posix" and mode & 0o077):
            raise PermissionError("Federation state must be a private regular file")
        with connection(self.path, write=True) as db:
            version = db.execute("PRAGMA user_version").fetchone()[0]
            if version == 0:
                for statement in _SCHEMA:
                    db.execute(statement)
                db.execute(
                    "INSERT INTO instance(singleton, private_key) VALUES (1, ?)",
                    (Ed25519PrivateKey.generate().private_bytes_raw(),),
                )
            if version in (0, 1):
                db.execute(_BINDING_EVENTS)
            if version in (0, 1, 2):
                db.execute(
                    "ALTER TABLE peer ADD COLUMN active INTEGER NOT NULL DEFAULT 1 CHECK(active IN (0,1))"
                )
                db.execute(
                    "ALTER TABLE peer ADD COLUMN generation TEXT NOT NULL DEFAULT 'legacy'"
                )
                db.execute(
                    "ALTER TABLE invitation ADD COLUMN retired INTEGER NOT NULL DEFAULT 0 CHECK(retired IN (0,1))"
                )
                db.execute(_PAIR_REVOCATION)
                db.execute("PRAGMA user_version=3")
            elif version != 3:
                raise RuntimeError("Unsupported federation database version")

    def _connection(self, *, write=False):
        # The business startup alone creates the file and key. Starting the
        # management listener first must not create a second identity.
        if not self.path.is_file() or self.path.stat().st_size == 0:
            raise ContractError(503, "instance_unavailable", "请先启动业务服务")
        return connection(self.path, write=write)

    @staticmethod
    def _local(db):
        row = db.execute("SELECT * FROM instance WHERE singleton=1").fetchone()
        key = Ed25519PrivateKey.from_private_bytes(row["private_key"])
        public = key.public_key().public_bytes_raw()
        identity = InstanceIdentity(
            instance_id=instance_id(public), public_key=public.hex()
        )
        binding = (
            InstanceBinding(
                identity=identity, domain=row["domain"], revision=row["revision"]
            )
            if row["domain"]
            else None
        )
        return key, identity, binding

    def local(self):
        with self._connection() as db:
            return self._local(db)

    def status(self):
        with self._connection() as db:
            _, identity, binding = self._local(db)
            rows = db.execute("SELECT * FROM peer WHERE active=1 ORDER BY instance_id")
            return FederationStatus(
                identity=identity,
                binding=binding,
                peers=[_binding(row) for row in rows],
            )

    def bind(self, draft: BindDomain):
        with self._connection(write=True) as db:
            _, identity, current = self._local(db)
            revision = current.revision if current else 0
            if revision != draft.expected_revision:
                raise binding_conflict()
            if current and draft.domain == current.domain:
                return current
            if db.execute(
                "SELECT 1 FROM peer WHERE domain=?", (draft.domain,)
            ).fetchone():
                raise conflict("domain_in_use", "该域名已绑定其他实例")
            db.execute(
                "UPDATE instance SET domain=?, revision=? WHERE singleton=1",
                (draft.domain, revision + 1),
            )
            db.execute("UPDATE peer SET retry_at=0")
            return InstanceBinding(
                identity=identity, domain=draft.domain, revision=revision + 1
            )

    def create_invitation(self, issuer, recipient, now, expires_at):
        with self._connection(write=True) as db:
            key, _, current = self._local(db)
            if current != issuer:
                raise binding_conflict()
            db.execute(
                "DELETE FROM invitation WHERE accepted=0 AND expires_at<=?", (now,)
            )
            recipient_id = recipient.identity.instance_id
            if db.execute(
                "SELECT 1 FROM peer WHERE instance_id=? AND active=1", (recipient_id,)
            ).fetchone():
                raise conflict("already_paired", "该实例已配对")
            self._check_peer_slot(db, current, recipient, allow_new=True)
            invite = Invitation(
                invite_id=token_hex(32),
                issuer=issuer,
                recipient_id=recipient_id,
                expires_at=expires_at,
            )
            db.execute(
                """INSERT INTO invitation(invite_id, recipient_id, issuer_revision, expires_at)
                   VALUES (?, ?, ?, ?)""",
                (invite.invite_id, recipient_id, issuer.revision, expires_at),
            )
            return key, invite

    @staticmethod
    def _check_invitation(db, acceptance, current, now):
        row = db.execute(
            "SELECT * FROM invitation WHERE invite_id=?", (acceptance.invite_id,)
        ).fetchone()
        if (
            row is None
            or row["recipient_id"] != acceptance.recipient.identity.instance_id
            or current is None
            or current.identity.instance_id != acceptance.issuer_id
        ):
            raise ContractError(403, "invitation_rejected", "实例邀请与接受方不匹配")
        if row["retired"]:
            raise conflict("invitation_expired", "实例邀请已失效，请重新发起")
        if not row["accepted"] and (
            row["expires_at"] <= now or row["issuer_revision"] != current.revision
        ):
            raise conflict("invitation_expired", "实例邀请已失效，请重新发起")
        return row

    def check_invitation(self, acceptance, now):
        with self._connection() as db:
            _, _, current = self._local(db)
            self._check_invitation(db, acceptance, current, now)

    def accept_invitation(self, acceptance, expected, now):
        with self._connection(write=True) as db:
            key, _, current = self._local(db)
            if current != expected:
                raise binding_conflict()
            invitation = self._check_invitation(db, acceptance, current, now)
            generation = ticket_generation(acceptance.invite_id)
            existing = self._peer_row(db, acceptance.recipient.identity.instance_id)
            if invitation["accepted"]:
                if (
                    not existing
                    or not existing["active"]
                    or existing["generation"] not in ("legacy", generation)
                ):
                    raise conflict("invitation_expired", "实例邀请已失效，请重新发起")
                generation = existing["generation"]
            elif existing and existing["active"]:
                raise conflict("already_paired", "该实例已配对")
            self._save_peer(
                db,
                current,
                acceptance.recipient,
                now,
                allow_new=True,
                generation=generation,
            )
            db.execute(
                "UPDATE invitation SET accepted=1 WHERE invite_id=?",
                (acceptance.invite_id,),
            )
            return key, generation

    @staticmethod
    def _check_peer_slot(db, local, peer, *, allow_new):
        identity = peer.identity
        row = db.execute(
            "SELECT * FROM peer WHERE instance_id=?", (identity.instance_id,)
        ).fetchone()
        if row:
            if row["public_key"] != identity.public_key:
                raise wrong_identity()
            previous = _binding(row)
            if peer.revision < previous.revision:
                return previous
            if peer.revision == previous.revision and peer != previous:
                raise binding_conflict()
        elif not allow_new:
            raise ContractError(403, "peer_required", "该实例尚未配对")
        occupied = db.execute(
            "SELECT 1 FROM peer WHERE domain=? AND instance_id<>?",
            (peer.domain, identity.instance_id),
        ).fetchone()
        if local.domain == peer.domain or occupied:
            raise conflict("domain_in_use", "该域名已绑定其他实例")
        return peer

    def check_peer_slot(self, local, peer):
        with self._connection() as db:
            _, _, current = self._local(db)
            if current != local:
                raise binding_conflict()
            self._check_peer_slot(db, current, peer, allow_new=True)

    @classmethod
    def _save_peer(
        cls,
        db,
        local,
        peer,
        now,
        *,
        allow_new,
        acknowledged_revision=0,
        generation=None,
    ):
        latest = cls._check_peer_slot(db, local, peer, allow_new=allow_new)
        peer = latest
        identity = peer.identity
        row = db.execute(
            "SELECT * FROM peer WHERE instance_id=?", (identity.instance_id,)
        ).fetchone()
        if generation is not None:
            if db.execute(
                "SELECT 1 FROM revoked_pair WHERE peer_id=? AND generation=?",
                (identity.instance_id, generation),
            ).fetchone():
                raise conflict("invitation_expired", "实例邀请已失效，请重新发起")
            if row and row["generation"] != generation:
                db.execute(
                    "INSERT INTO revoked_pair(peer_id,generation,pending) VALUES (?,?,0) ON CONFLICT DO NOTHING",
                    (identity.instance_id, row["generation"]),
                )
        elif row and not row["active"]:
            raise ContractError(403, "peer_required", "该实例尚未配对")
        db.execute(
            """INSERT INTO peer(instance_id, public_key, domain, revision, announced_revision,generation)
               VALUES (?, ?, ?, ?, ?,?)
               ON CONFLICT(instance_id) DO UPDATE SET
                 domain=excluded.domain, revision=excluded.revision, active=1,
                 generation=excluded.generation""",
            (
                identity.instance_id,
                identity.public_key,
                peer.domain,
                peer.revision,
                acknowledged_revision,
                generation
                if generation is not None
                else (row["generation"] if row else "legacy"),
            ),
        )
        if row and row["domain"] != peer.domain:
            _write_event(db, "peer_rebound", _binding(row), peer, now)
        return peer

    def save_peer(
        self,
        local,
        peer,
        now,
        *,
        allow_new=False,
        acknowledged_revision=0,
        generation=None,
    ):
        with self._connection(write=True) as db:
            _, _, current = self._local(db)
            if local != current:
                raise binding_conflict()
            return self._save_peer(
                db,
                current,
                peer,
                now,
                allow_new=allow_new,
                acknowledged_revision=acknowledged_revision,
                generation=generation,
            )

    def record_conflict(self, previous, observed, now):
        with self._connection(write=True) as db:
            row = db.execute(
                "SELECT * FROM peer WHERE instance_id=?",
                (previous.identity.instance_id,),
            ).fetchone()
            if row and _binding(row) == previous:
                _write_event(db, "peer_identity_conflict", previous, observed, now)

    def binding_events(self, after_sequence, limit):
        with self._connection() as db:
            rows = db.execute(
                "SELECT * FROM binding_event WHERE sequence>? ORDER BY sequence LIMIT ?",
                (after_sequence, limit + 1),
            ).fetchall()
        items = [
            FederationBindingEvent(
                sequence=row["sequence"],
                kind=row["kind"],
                recorded_at=row["recorded_at"],
                previous=InstanceBinding.model_validate_json(row["previous"]),
                observed=InstanceBinding.model_validate_json(row["observed"]),
            )
            for row in rows[:limit]
        ]
        return FederationBindingEvents(
            items=items,
            next_after_sequence=items[-1].sequence if items else after_sequence,
            has_more=len(rows) > limit,
        )

    @staticmethod
    def _peer_row(db, instance_id):
        return db.execute(
            "SELECT * FROM peer WHERE instance_id=?", (instance_id,)
        ).fetchone()

    def peer(self, instance_id, *, include_inactive=False):
        with self._connection() as db:
            row = self._peer_row(db, instance_id)
            if row is None or (not include_inactive and not row["active"]):
                raise ContractError(403, "peer_required", "该实例尚未配对")
            return _binding(row)

    def origin(self, local_id, instance_id):
        with self._connection() as db:
            if instance_id == local_id:
                row = db.execute(
                    "SELECT domain FROM instance WHERE singleton=1"
                ).fetchone()
            else:
                row = db.execute(
                    "SELECT domain FROM peer WHERE instance_id=? AND active=1",
                    (instance_id,),
                ).fetchone()
        return Origin(instance_id=instance_id, domain=row["domain"] if row else None)

    def generation(self, instance_id):
        with self._connection() as db:
            row = self._peer_row(db, instance_id)
            if row is None or not row["active"]:
                raise ContractError(403, "peer_required", "该实例尚未配对")
            return row["generation"]

    def deactivate(self, instance_id, *, generation=None, notify=False):
        with self._connection(write=True) as db:
            peer = self._peer_row(db, instance_id)
            if peer is None:
                raise ContractError(403, "peer_required", "该实例尚未配对")
            revoked = generation if generation is not None else peer["generation"]
            db.execute(
                """INSERT INTO revoked_pair(peer_id,generation,pending) VALUES (?,?,?)
                   ON CONFLICT DO NOTHING""",
                (instance_id, revoked, int(notify)),
            )
            if peer["active"] and peer["generation"] == revoked:
                db.execute(
                    "UPDATE peer SET active=0 WHERE instance_id=?", (instance_id,)
                )
                db.execute(
                    "UPDATE invitation SET retired=1 WHERE recipient_id=?",
                    (instance_id,),
                )
            return revoked, peer["generation"] == revoked

    def next_revocation(self, now):
        with self._connection(write=True) as db:
            row = db.execute(
                """SELECT peer.*,r.generation AS revoked FROM revoked_pair r
                   JOIN peer ON peer.instance_id=r.peer_id WHERE r.pending=1 AND r.retry_at<=?
                   ORDER BY r.retry_at,r.peer_id LIMIT 1""",
                (now,),
            ).fetchone()
            if not row:
                return None
            db.execute(
                "UPDATE revoked_pair SET retry_at=? WHERE peer_id=? AND generation=?",
                (now + 2, row["instance_id"], row["revoked"]),
            )
            key, identity, _ = self._local(db)
            return key, identity, _binding(row), row["revoked"]

    def acknowledge_revocation(self, instance_id, generation):
        with self._connection(write=True) as db:
            db.execute(
                "UPDATE revoked_pair SET pending=0 WHERE peer_id=? AND generation=?",
                (instance_id, generation),
            )

    def claim_notice(self, now):
        with self._connection() as db:
            candidates = db.execute(
                """SELECT instance_id FROM peer, instance WHERE active=1 AND announced_revision < instance.revision
                   AND retry_at <= ? ORDER BY retry_at, instance_id LIMIT 1""",
                (now,),
            ).fetchone()
        if candidates is None:
            return None
        with self._connection(write=True) as db:
            key, _, local = self._local(db)
            row = db.execute(
                """UPDATE peer SET retry_at=? WHERE instance_id=? AND active=1 AND retry_at<=?
                   AND announced_revision<? RETURNING *""",
                (now + 30, candidates["instance_id"], now, local.revision),
            ).fetchone()
            return (key, local, _binding(row)) if row else None

    def acknowledge_notice(self, peer_id, revision):
        with self._connection(write=True) as db:
            db.execute(
                "UPDATE peer SET announced_revision=max(announced_revision, ?) WHERE instance_id=?",
                (revision, peer_id),
            )
