"""Real loopback CLI evidence for account deletion, succession and group dissolution."""

import time
from pathlib import Path

from bb_auth_contract.admin import PREFIX
from bb_auth_contract.chat import SendMessage
from bb_auth_contract.deletion import (
    SELF_DELETE_PATH,
    ConfirmAccountDeletion,
    ConfirmGroupDissolution,
)
from bb_auth_contract.group import PROFILE_REVISION_HEADER
from test_admin_http import cli_environment, group_call, register_http_user, running

from bb_server.storage import connection


def admin_headers(api, origin):
    headers = {"Origin": origin, "X-BB-Admin": "1"}
    password = "Synthetic-Deletion-123!"
    login = api.post(
        PREFIX + "/login",
        json={"username": "admin", "password": "admin"},
        headers=headers,
    )
    assert login.status_code == 200
    changed = api.post(
        PREFIX + "/password",
        json={"old_password": "admin", "new_password": password},
        headers={**headers, "X-CSRF-Token": login.json()["csrf_token"]},
    )
    assert changed.status_code == 204
    login = api.post(
        PREFIX + "/login",
        json={"username": "admin", "password": password},
        headers=headers,
    )
    assert login.status_code == 200
    return {**headers, "X-CSRF-Token": login.json()["csrf_token"]}


def send(api, auth, nonce, **target):
    body = SendMessage.model_validate(
        {
            **target,
            "client_nonce": nonce.replace(" ", "-"),
            "content": [{"type": "text", "text": nonce}],
        }
    )
    response = api.post(
        "/messages", headers=auth, json=body.model_dump(exclude_none=True)
    )
    assert response.status_code == 200, response.text
    return response.json()


def notices(api, auth, kind, **params):
    result = group_call(api, auth, "list_notices", **params).json()
    return [item for item in result["items"] if item["type"] == kind], result[
        "pending_count"
    ]


def join(api, owner, member, conversation):
    group_call(api, member, "apply_to_group", conversation=conversation)
    application = notices(api, owner, "group_application", filter="pending")[0][0]
    group_call(
        api,
        owner,
        "execute_notice_action",
        notification_id=application["id"],
        action_id="approve",
    )


def delete_as_admin(api, auth, account):
    body = ConfirmAccountDeletion(confirm_account=account)
    return api.post(
        f"{PREFIX}/users/{account}/delete", headers=auth, json=body.model_dump()
    )


def test_real_account_deletion_succession_rollback_and_retry(tmp_path):
    env, admin_url, business_url = cli_environment(tmp_path)
    env["BB_SESSION_MAINTENANCE_SECONDS"] = "0.2"
    path = Path(env["BB_DATABASE_PATH"])
    with (
        running("bb-server", env, business_url, tmp_path / "business.log") as business,
        running("bb-admin", env, admin_url, tmp_path / "admin.log") as admin,
    ):
        headers = admin_headers(admin, admin_url)
        owner, owner_auth = register_http_user(business, "Group Founder")
        _, departed_auth = register_http_user(business, "Departed Member")
        early, early_auth = register_http_user(business, "Early Successor")
        later, later_auth = register_http_user(business, "Later Successor")
        _, witness_auth = register_http_user(business, "Witness Member")
        peer, peer_auth = register_http_user(business, "Direct Counterpart")
        _, applicant_auth = register_http_user(business, "Pending Applicant")
        main = group_call(
            business,
            owner_auth,
            "create_group",
            name="Succession Group",
            operation_id="main",
        ).json()
        solo = group_call(
            business, owner_auth, "create_group", name="Solo Group", operation_id="solo"
        ).json()
        main_number, solo_number = main["group_number"], solo["group_number"]
        target = {"conversation": main["conversation"]}
        join(business, owner_auth, departed_auth, main["conversation"])
        group_call(business, departed_auth, "leave_group", **target)
        join(business, owner_auth, early_auth, main["conversation"])
        join(business, owner_auth, later_auth, main["conversation"])
        join(business, owner_auth, witness_auth, main["conversation"])
        group_call(business, applicant_auth, "apply_to_group", **target)
        assert (
            notices(business, owner_auth, "group_application", filter="pending")[1] == 1
        )
        group_post = send(business, owner_auth, "founder history", **target)
        solo_post = send(
            business, owner_auth, "solo history", conversation=solo["conversation"]
        )
        direct = send(
            business, owner_auth, "deleted private history", target_account=peer
        )
        early_direct = send(
            business, peer_auth, "second private history", target_account=early
        )
        upload = business.post(
            "/media",
            headers=peer_auth,
            data={"target_account": owner},
            files={"file": ("synthetic.txt", b"private synthetic bytes", "text/plain")},
        )
        assert upload.status_code == 200, upload.text
        private_media = "/media/" + upload.json()["media_id"]
        media_file = Path(env["BB_MEDIA_DIRECTORY"]) / upload.json()["media_id"]
        assert media_file.is_file()
        assert (
            business.get(private_media, headers=peer_auth).content
            == b"private synthetic bytes"
        )
        profile_before = group_call(
            business, early_auth, "find_group", group_number=main_number
        )

        user_endpoint = f"{PREFIX}/users/{owner}/delete"
        body = {"confirm_account": owner}
        assert (
            business.post(user_endpoint, headers=owner_auth, json=body).status_code
            == 404
        )
        assert admin.post(user_endpoint, json=body).status_code == 403
        mismatch = admin.post(
            user_endpoint, headers=headers, json={"confirm_account": peer}
        )
        assert (
            mismatch.status_code == 422
            and mismatch.json()["error"]["code"] == "confirmation_mismatch"
        )

        with connection(path, write=True) as db:
            db.execute(
                """CREATE TRIGGER fail_deletion BEFORE UPDATE OF deleted_at ON users
                BEGIN SELECT RAISE(ABORT,'synthetic write fault'); END"""
            )
        assert delete_as_admin(admin, headers, owner).status_code == 503
        assert (
            group_call(
                business, early_auth, "find_group", group_number=main_number
            ).json()
            == profile_before.json()
        )
        assert (
            group_call(
                business, owner_auth, "find_group", group_number=solo_number
            ).json()["status"]
            == "active"
        )
        assert (
            business.get("/messages/" + direct["id"], headers=peer_auth).json()
            == direct
        )
        assert notices(business, early_auth, "group_owner_transferred") == ([], 0)
        assert notices(business, witness_auth, "group_owner_transferred") == ([], 0)
        with connection(path, write=True) as db:
            db.execute("DROP TRIGGER fail_deletion")

        for _ in range(2):
            deleted = delete_as_admin(admin, headers, owner)
            assert deleted.status_code == 204, deleted.text
        assert business.get("/auth/session", headers=owner_auth).status_code == 401
        assert (
            business.post(
                "/auth/login", json={"account": owner, "password": "Abc123"}
            ).status_code
            == 401
        )
        assert (
            business.get("/messages/" + direct["id"], headers=peer_auth).status_code
            == 404
        )
        assert business.get(private_media, headers=peer_auth).status_code == 404
        denied = business.post(
            "/messages",
            headers=peer_auth,
            json={
                "target_account": owner,
                "client_nonce": "later",
                "content": [{"type": "text", "text": "denied"}],
            },
        )
        assert denied.status_code == 404
        deadline = time.monotonic() + 5
        while media_file.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        assert not media_file.exists()
        assert (
            business.get(
                "/messages/" + early_direct["id"], headers=peer_auth
            ).status_code
            == 200
        )
        direct_page = business.get("/chat/conversations", headers=peer_auth).json()
        assert {item["peer_account"] for item in direct_page["items"]} == {early}
        assert (
            business.get("/messages/" + group_post["id"], headers=witness_auth).json()
            == group_post
        )
        profile = group_call(
            business, early_auth, "find_group", group_number=main_number
        )
        assert (
            profile.json()["role"] == "owner"
            and profile.json()["allow_member_invites"] is False
        )
        assert (
            profile.headers[PROFILE_REVISION_HEADER]
            != profile_before.headers[PROFILE_REVISION_HEADER]
        )
        assert (
            group_call(
                business, witness_auth, "find_group", group_number=solo_number
            ).json()["status"]
            == "dissolved"
        )
        assert (
            business.get(
                "/messages/" + solo_post["id"], headers=witness_auth
            ).status_code
            == 404
        )

        def transfers(auth):
            return notices(business, auth, "group_owner_transferred")

        def expect_transfer(auth, heir, name, pending):
            items, pending_count = transfers(auth)
            assert pending_count == pending
            item = items[0]
            assert item["state"] == "informational" and item["actions"] == []
            assert item["link"] == {"type": "group", "id": main_number}
            assert all(
                part in item["text"]
                for part in ("Succession Group", main_number, heir, name)
            )
            return items

        assert len(expect_transfer(early_auth, early, "Early Successor", 1)) == 1
        assert len(expect_transfer(later_auth, early, "Early Successor", 0)) == 1
        assert len(expect_transfer(witness_auth, early, "Early Successor", 0)) == 1
        assert (
            transfers(departed_auth)
            == transfers(peer_auth)
            == transfers(applicant_auth)
            == ([], 0)
        )
        forwarded = notices(
            business, early_auth, "group_application", filter="pending"
        )[0][0]
        group_call(
            business,
            early_auth,
            "execute_notice_action",
            notification_id=forwarded["id"],
            action_id="approve",
        )
        update_route = "/chat/groups/update"
        assert (
            business.post(
                update_route,
                headers=witness_auth,
                json={**target, "description": "Denied"},
            ).status_code
            == 403
        )
        group_call(
            business, early_auth, "update_group", **target, description="Owner can edit"
        )
        assert (
            business.post(
                SELF_DELETE_PATH, headers=early_auth, json={"confirm_account": peer}
            ).status_code
            == 422
        )
        response = business.post(
            SELF_DELETE_PATH, headers=early_auth, json={"confirm_account": early}
        )
        assert response.status_code == 204, response.text
        assert (
            business.post(
                SELF_DELETE_PATH, headers=early_auth, json={"confirm_account": early}
            ).status_code
            == 401
        )
        assert (
            business.get(
                "/messages/" + early_direct["id"], headers=peer_auth
            ).status_code
            == 404
        )
        assert (
            business.get("/messages/" + group_post["id"], headers=later_auth).json()
            == group_post
        )
        assert (
            group_call(
                business, later_auth, "find_group", group_number=main_number
            ).json()["role"]
            == "owner"
        )
        assert len(expect_transfer(witness_auth, later, "Later Successor", 0)) == 2
        assert len(expect_transfer(applicant_auth, later, "Later Successor", 0)) == 1
        assert transfers(departed_auth) == ([], 0)
        group_rows = admin.get(PREFIX + "/groups").json()["items"]
        assert all(
            row["creator"] == {"account": owner, "username": "Group Founder"}
            for row in group_rows
        )
        assert {
            row["account"] for row in admin.get(PREFIX + "/users").json()["items"]
        }.isdisjoint({owner, early})
        with connection(path) as db:
            assert not db.execute("PRAGMA foreign_key_check").fetchall()
            assert [
                tuple(row)
                for row in db.execute(
                    """SELECT kind,recipient FROM bb_notices
                    WHERE link_id=? AND kind IN ('group_dissolved','group_owner_transferred')""",
                    (solo_number,),
                )
            ] == [("group_dissolved", owner)]
            assert not db.execute(
                "SELECT 1 FROM chat_conversations WHERE kind='direct'"
            ).fetchall()
            assert (
                db.execute(
                    "SELECT 1 FROM messages WHERE id=?", (solo_post["id"],)
                ).fetchone()
                is None
            )
            assert (
                db.execute(
                    "SELECT 1 FROM media WHERE id=?", (upload.json()["media_id"],)
                ).fetchone()
                is None
            )

        dissolve_path = f"{PREFIX}/groups/{main_number}/dissolve"
        payload = ConfirmGroupDissolution(confirm_group_number=main_number).model_dump()
        assert admin.post(dissolve_path, json=payload).status_code == 403
        mismatch = admin.post(
            dissolve_path, headers=headers, json={"confirm_group_number": solo_number}
        )
        assert mismatch.status_code == 422
        for _ in range(2):
            ended = admin.post(dissolve_path, headers=headers, json=payload)
            assert ended.status_code == 204, ended.text
        assert (
            group_call(
                business, later_auth, "find_group", group_number=main_number
            ).json()["status"]
            == "dissolved"
        )
        assert (
            business.get(
                "/messages/" + group_post["id"], headers=witness_auth
            ).status_code
            == 404
        )
        dissolved, pending = notices(business, witness_auth, "group_dissolved")
        assert (
            pending == 0
            and len(dissolved) == 1
            and dissolved[0]["link"]["id"] == main_number
        )
