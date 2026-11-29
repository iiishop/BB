"""Persist confirmed requests and the commit point with the management identity."""

from bb_auth_contract.admin import UpdateTask

from bb_server.storage import connection


class UpdateStore:
    def __init__(self, path):
        self.path = path

    def start(self, settings):
        with connection(self.path, write=True) as db:
            db.execute("""
                CREATE TABLE IF NOT EXISTS bb_update_deployment (
                    id INTEGER PRIMARY KEY CHECK (id=1),
                    settings TEXT NOT NULL,
                    active_sha TEXT
                )
            """)
            db.execute("""
                CREATE TABLE IF NOT EXISTS bb_update_tasks (
                    id INTEGER PRIMARY KEY,
                    plan_id TEXT UNIQUE NOT NULL,
                    from_sha TEXT NOT NULL,
                    target_sha TEXT NOT NULL,
                    state TEXT NOT NULL,
                    phase TEXT NOT NULL,
                    issue_code TEXT
                )
            """)
            db.execute(
                "INSERT OR IGNORE INTO bb_update_deployment VALUES (1, ?, NULL)",
                (settings,),
            )
            if (
                db.execute("SELECT settings FROM bb_update_deployment").fetchone()[0]
                != settings
            ):
                raise ValueError("Managed business locations or listener changed")

    @staticmethod
    def task(db, plan_id=None):
        if plan_id is None:
            return db.execute(
                "SELECT * FROM bb_update_tasks ORDER BY id DESC LIMIT 1"
            ).fetchone()
        return db.execute(
            "SELECT * FROM bb_update_tasks WHERE plan_id=?", (str(plan_id),)
        ).fetchone()

    @staticmethod
    def wire(row):
        if row is None:
            return None
        return UpdateTask.model_validate(
            {
                key: row[key]
                for key in ("plan_id", "from_sha", "target_sha", "state", "issue_code")
            }
        )

    def current(self):
        with connection(self.path) as db:
            return self.task(db)

    def active(self):
        with connection(self.path) as db:
            return db.execute("SELECT active_sha FROM bb_update_deployment").fetchone()[
                0
            ]

    def set_initial(self, sha):
        with connection(self.path, write=True) as db:
            db.execute(
                "UPDATE bb_update_deployment SET active_sha=? WHERE active_sha IS NULL",
                (sha,),
            )

    def advance(self, row, state, phase, issue=None, *, active=None):
        with connection(self.path, write=True) as db:
            db.execute(
                "UPDATE bb_update_tasks SET state=?, phase=?, issue_code=? WHERE id=?",
                (state, phase, issue, row["id"]),
            )
            if active is not None:
                db.execute("UPDATE bb_update_deployment SET active_sha=?", (active,))
