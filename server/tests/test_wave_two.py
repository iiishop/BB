"""Wave 2 behavior through the business listener and signed peer ingress."""

import base64

from bb_auth_contract import space_federation as contract
from space_support import call, publish
from test_chat_app import _chat, _request, app_nodes
from test_federation import DOMAINS
from test_federation_directory import ACCOUNT, _login
from test_federation_recovery import _until
from test_space import png


def space_call(api, auth, action, *, status=200, **body):
    request, response = contract.CLIENT[action]
    request.model_validate(body)
    value = _request(api, auth, contract.PREFIX + "/" + action, body, status=status)
    if status == 200:
        response.model_validate(value)
    return value


def test_space_mix_same_source_revisions_and_revocation(tmp_path):
    with app_nodes(tmp_path) as (_, (ap, bp), _, bindings, routes, _, _):
        ah, bh = _login(ap, ACCOUNT), _login(bp, ACCOUNT)
        ar = (ACCOUNT, ah)
        br = (ACCOUNT, bh)
        origin = bindings[1]["identity"]["instance_id"]
        a_origin = bindings[0]["identity"]["instance_id"]
        local = publish(ap, ar, "from A")
        draft = call(bp, br, "create_draft", text="from B")["resource_id"]
        original = png()
        call(
            bp,
            br,
            "add_image",
            draft_id=draft,
            expected_version=1,
            filename="image.png",
            base64=base64.b64encode(original).decode("ascii"),
        )
        remote = call(bp, br, "publish_draft", draft_id=draft, expected_version=2)[
            "resource_id"
        ]
        post = {"instance_id": origin, "post_id": remote}
        page = space_call(ap, ah, "list_posts")
        assert {entry["post"]["post_id"] for entry in page["items"]} == {local, remote}
        assert not page["partial"]
        remote_card = next(entry for entry in page["items"] if entry["post"] == post)
        image_id = remote_card["images"][0]["image_id"]
        image_request = {"post": post, "image_id": image_id}
        image_path = contract.PREFIX + "/get_image"
        image = ap.post(image_path, headers=ah, json=image_request)
        assert (
            image.status_code == 200
            and base64.b64decode(image.json()["base64"]) == original
        )
        etag = {"If-None-Match": image.headers["etag"]}
        assert (
            ap.post(image_path, headers={**ah, **etag}, json=image_request).status_code
            == 304
        )
        thumb = space_call(ap, ah, "get_image", variant="thumb", **image_request)
        assert (
            thumb["mime_type"] == "image/jpeg"
            and base64.b64decode(thumb["base64"]) != original
        )
        feed_cursor = space_call(ap, ah, "list_posts", limit=1)["next_cursor"]
        late = publish(bp, br, "new B post")
        older = space_call(ap, ah, "list_posts", limit=1, cursor=feed_cursor)
        assert len(older["items"]) == 1 and older["items"][0]["post"]["post_id"] != late

        first = space_call(
            ap,
            ah,
            "create_comment",
            post=post,
            operation_id="comment-root",
            text="cross-server",
        )
        reply = space_call(
            ap,
            ah,
            "create_comment",
            post=post,
            operation_id="comment-child",
            reply_to=first["comment"]["comment_id"],
            text="nested",
        )
        assert reply["root_id"] == first["comment"]["comment_id"]
        assert space_call(bp, bh, "list_comments", post=post, root_id=reply["root_id"])[
            "items"
        ] == [reply]
        assert space_call(
            ap, ah, "set_like", post=post, operation_id="like-op", liked=True
        )["liked"]
        assert space_call(ap, ah, "get_post", post=post)["items"][0]["like_count"] == 1

        result = space_call(
            ap, ah, "repost", original=post, operation_id="reference", text="quote"
        )
        saved = result["post"]
        assert saved["instance_id"] == a_origin
        author = next(
            entry["author"]["user"] for entry in page["items"] if entry["post"] == post
        )
        call(
            bp,
            br,
            "update_post_visibility",
            post_id=remote,
            expected_version=1,
            visibility="followers",
        )
        restricted = space_call(ap, ah, "get_post", post=saved)["items"][0][
            "reference_preview"
        ]
        assert (
            restricted["message"] == "原帖收紧了可见范围" and restricted["images"] == []
        )
        assert restricted["text"] is None
        assert (
            ap.post(image_path, headers={**ah, **etag}, json=image_request).status_code
            == 404
        )
        locked = next(
            entry
            for entry in space_call(ap, ah, "list_posts")["items"]
            if entry["post"] == post
        )
        assert (
            locked["access"] == "followers_only"
            and "text" not in locked
            and "images" not in locked
        )

        follow = space_call(
            ap,
            ah,
            "set_follow",
            author=author,
            operation_id="follow-op",
            following=True,
        )
        assert follow["following"] and follow["revision"] == 1
        assert space_call(ap, ah, "get_post", post=post)["items"][0]["text"] == "from B"
        undo = space_call(
            ap,
            ah,
            "set_follow",
            author=author,
            operation_id="unfollow-op",
            following=False,
        )
        assert not undo["following"] and undo["revision"] == 2
        assert not space_call(ap, ah, "get_post", post=post)["items"]

        port = routes.pop(DOMAINS[1])
        try:
            disconnected = space_call(ap, ah, "list_posts")
            assert disconnected["partial"]
            assert all(
                entry["post"]["instance_id"] == a_origin
                for entry in disconnected["items"]
            )
        finally:
            routes[DOMAINS[1]] = port
        call(
            bp,
            br,
            "update_post_visibility",
            post_id=remote,
            expected_version=2,
            visibility="public",
        )
        restored = space_call(ap, ah, "get_post", post=saved)["items"][0][
            "reference_preview"
        ]
        assert restored["access"] == "readable" and restored["text"] == "from B"
        space_call(ap, ah, "list_posts")
        events = _request(ap, ah, "/events?include_federation=true")["items"]
        assert any(
            event["type"] == "space.access_revoked" and event["resource"] == post
            for event in events
        )
        assert not any(
            event["type"].startswith("space.")
            for event in _request(ap, ah, "/events")["items"]
        )


def test_federated_profile_conditional_reads_and_replay(tmp_path):
    with app_nodes(tmp_path) as (_, (ap, bp), _, bindings, _, _, _):
        ah, bh = _login(ap, ACCOUNT), _login(bp, ACCOUNT)
        origin = bindings[1]["identity"]["instance_id"]
        resolved = _chat(
            ap, ah, "/directory/resolve-number", {"kind": "user", "number": ACCOUNT}
        )
        peer = next(
            hit["ref"]
            for hit in resolved["candidates"]
            if hit["ref"]["instance_id"] == origin
        )
        selected = _chat(ap, ah, "/directory/resolve-ref", {"target_ref": peer})
        resource = "/chat/app/users/" + selected["user_id"]
        for ending in ("/profile", "/avatar", "/cover"):
            first = ap.get(resource + ending, headers=ah)
            assert first.status_code == 200, first.text
            assert (
                ap.get(
                    resource + ending,
                    headers={**ah, "If-None-Match": first.headers["ETag"]},
                ).status_code
                == 304
            )
        changed = bp.patch(
            "/me/profile", headers=bh, json={"signature": "联邦资料更新"}
        )
        assert changed.status_code == 200, changed.text
        updated = ap.get(resource + "/profile", headers=ah)
        assert updated.json()["signature"] == "联邦资料更新"
        _until(
            lambda: _request(ap, ah, "/events?include_federation=true"),
            lambda page: any(
                event["type"] == "profile.changed" and event["resource"] == peer
                for event in page["items"]
            ),
        )
