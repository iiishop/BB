"""The author and visiting peers read the same Space interactions and live feed."""

from base64 import b64encode
from uuid import uuid4

from space_support import call, publish
from test_chat_app import app_nodes
from test_federation_directory import ACCOUNT, SECOND, _login
from test_space import png
from test_wave_two import space_call

from bb_server.storage import connection


def test_home_post_reflects_remote_interactions(tmp_path):
    with app_nodes(tmp_path) as (_, (a, b), _, bindings, _, _, _):
        ah, bh = _login(a, ACCOUNT), _login(b, ACCOUNT)
        author = (ACCOUNT, bh)
        local_reader = (SECOND, _login(b, SECOND))
        pid = publish(b, author)
        post = {"instance_id": bindings[1]["identity"]["instance_id"], "post_id": pid}
        for operation in ("remote-like", "remote-like-retry"):
            space_call(a, ah, "set_like", post=post, liked=True, operation_id=operation)
        call(b, local_reader, "set_like", post_id=pid, liked=True)
        remote_comments = [
            space_call(
                a,
                ah,
                "create_comment",
                post=post,
                text=f"remote comment {i}",
                operation_id=f"remote-root-{i}",
            )
            for i in range(6)
        ]
        assert (
            remote_comments[0]["author"]["user"]["instance_id"]
            == (bindings[0]["identity"]["instance_id"])
        )
        roots = space_call(a, ah, "list_comments", post=post)["items"]
        assert roots == remote_comments
        root_id = roots[0]["comment"]["comment_id"]
        call(b, author, "delete_comment", comment_id=root_id, status=403)
        local_reply = call(
            b,
            local_reader,
            "create_comment",
            post_id=pid,
            text="local reply",
            reply_to_id=root_id,
        )["resource_id"]
        remote_reply = space_call(
            a,
            ah,
            "create_comment",
            post=post,
            reply_to=local_reply,
            text="reply to local reader",
            operation_id="reply-to-local",
        )
        assert remote_reply["root_id"] == root_id
        replies = space_call(a, ah, "list_comments", post=post, root_id=root_id)[
            "items"
        ]
        assert [item["text"] for item in replies] == [
            "local reply",
            "reply to local reader",
        ]
        assert "reply_to_author" not in roots[0]
        assert replies[0]["reply_to_author"] == roots[0]["author"]
        assert replies[1] == remote_reply
        assert remote_reply["reply_to_author"] == replies[0]["author"]
        assert space_call(a, ah, "get_post", post=post)["items"][0]["like_count"] == 2

        detail = call(b, author, "get_post", post_id=pid)
        assert not detail["liked"]
        assert (
            detail["like_count"],
            detail["comment_count"],
            detail["root_count"],
        ) == (2, 8, 6)
        assert len(detail["preview_comments"]) == 5
        assert detail["remaining_roots"] == 1
        branch = detail["preview_comments"][0]
        assert branch["root"]["comment_id"] == root_id
        assert branch["root"]["author"]["username"] == roots[0]["author"]["username"]
        remote_ref = roots[0]["author"]["user"]
        assert branch["root"]["author"] == {
            "account": "10000000",
            "username": roots[0]["author"]["username"],
            "avatar_url": "",
            "user_ref": remote_ref,
        }
        assert "user_ref" not in detail["author"]
        assert not branch["root"]["can_delete"]
        assert branch["replies"][0]["comment_id"] == local_reply
        assert branch["replies"][0]["reply_to_author"] == branch["root"]["author"]
        assert branch["replies"][1]["reply_to_author"]["account"] == SECOND
        assert "user_ref" not in branch["replies"][0]["author"]
        assert "user_ref" not in branch["replies"][1]["reply_to_author"]
        assert branch["replies"][1]["author"]["user_ref"] == remote_ref
        assert call(b, author, "list_posts")["items"] == [detail]
        assert call(
            b,
            author,
            "list_profile_posts",
            target_account=ACCOUNT,
            timezone_offset_minutes=0,
        )["items"] == [detail]
        native_roots = call(b, author, "list_comments", post_id=pid)["items"]
        assert [item["comment_id"] for item in native_roots] == [
            item["comment"]["comment_id"] for item in roots
        ]
        assert (
            call(b, author, "list_comments", post_id=pid, root_id=root_id)["items"]
            == branch["replies"]
        )
        assert (
            call(b, author, "get_comment_context", comment_id=local_reply)["parent"]
            == branch["root"]
        )
        first_like = call(b, author, "list_likes", post_id=pid, limit=1)
        next_like = call(
            b,
            author,
            "list_likes",
            post_id=pid,
            limit=1,
            cursor=first_like["next_cursor"],
        )
        assert first_like["items"][0]["account"] == SECOND
        assert len(next_like["items"]) == 1 and not next_like["has_more"]
        assert "user_ref" not in first_like["items"][0]
        assert next_like["items"][0]["user_ref"] == remote_ref

        notices = call(b, author, "list_notifications")["items"]
        like = next(item for item in notices if item["kind"] == "like")
        assert (like["actor_count"], like["version"]) == (2, 2)
        assert like["actors"] == first_like["items"] + next_like["items"]
        remote_notice = next(item for item in notices if item["comment_id"] == root_id)
        assert (remote_notice["actors"], remote_notice["snippet"]) == (
            [branch["root"]["author"]],
            roots[0]["text"],
        )
        (reply_notice,) = call(b, local_reader, "list_notifications")["items"]
        assert reply_notice["snippet"] == remote_reply["text"]
        assert reply_notice["actors"][0]["user_ref"] == remote_ref
        assert any(
            item["notification_id"] == like["notification_id"]
            for item in call(b, author, "read_events")["items"]
        )

        space_call(
            a, ah, "set_like", post=post, liked=False, operation_id="remote-unlike"
        )
        call(b, local_reader, "delete_comment", comment_id=local_reply)
        assert call(b, author, "get_post", post_id=pid)["comment_count"] == 7
        assert (
            space_call(a, ah, "list_comments", post=post, root_id=root_id)["items"][0][
                "text"
            ]
            is None
        )
        like = next(
            item
            for item in call(b, author, "list_notifications")["items"]
            if item["kind"] == "like"
        )
        assert (like["actor_count"], like["version"]) == (1, 2)

        space_call(
            a, ah, "set_like", post=post, liked=True, operation_id="remote-relike"
        )
        like = next(
            item
            for item in call(b, author, "list_notifications")["items"]
            if item["kind"] == "like"
        )
        assert (like["actor_count"], like["version"]) == (2, 2)

        rep = space_call(
            b,
            local_reader[1],
            "repost",
            original=post,
            text="quote",
            operation_id="same-home-repost",
        )["post"]
        assert call(b, author, "get_post", post_id=pid)["repost_count"] == 1
        call(
            b,
            local_reader,
            "update_post_visibility",
            post_id=rep["post_id"],
            expected_version=1,
            visibility="private",
        )
        assert call(b, author, "get_post", post_id=pid)["repost_count"] == 0


def test_unread_snapshot_posts_survive_revision_and_public_restoration(tmp_path):
    with app_nodes(tmp_path) as ((_, source), (a, b), _, _, _, _, _):
        ah, bh = _login(a, ACCOUNT), _login(b, ACCOUNT)
        author = (ACCOUNT, bh)
        revised, restored, newest = [
            publish(b, author, text) for text in ("old", "restore", "newest")
        ]
        first = space_call(a, ah, "list_posts", limit=1)
        assert first["items"][0]["post"]["post_id"] == newest
        for version, visibility in enumerate(("followers", "public"), start=1):
            call(
                b,
                author,
                "update_post_visibility",
                post_id=restored,
                expected_version=version,
                visibility=visibility,
            )
        late = uuid4().hex
        with connection(source.database, write=True) as db:
            db.execute(
                "UPDATE space_posts SET version=version+1,text='revised' WHERE id=?",
                (revised,),
            )
            # Backdate the publication so sorting alone cannot keep it beyond the cursor.
            db.execute(
                """INSERT INTO space_posts(id,author,created_at,text,seq,visibility)
                   VALUES (?,?,'2020-01-01T00:00:00Z','late',
                     (SELECT max(seq)+1 FROM space_posts),'public')""",
                (late, ACCOUNT),
            )
        assert {
            item["post"]["post_id"] for item in space_call(a, ah, "list_posts")["items"]
        } == {newest, restored, revised, late}
        tail = space_call(a, ah, "list_posts", limit=2, cursor=first["next_cursor"])
        assert [
            (item["post"]["post_id"], item["version"], item["text"])
            for item in tail["items"]
        ] == [
            (restored, 3, "restore"),
            (revised, 2, "revised"),
        ]
        assert tail["next_cursor"] is None


def test_followed_author_feed_is_independent_of_page_size(tmp_path):
    with app_nodes(tmp_path) as (_, (a, b), _, _, _, _, _):
        reader, writer = _login(a, ACCOUNT), _login(b, ACCOUNT)
        home = (ACCOUNT, writer)
        old = publish(b, home, "first")
        (card,) = space_call(a, reader, "list_posts")["items"]
        author = card["author"]["user"]
        space_call(
            a,
            reader,
            "set_follow",
            author=author,
            following=True,
            operation_id="follow-first",
        )
        call(
            b,
            home,
            "update_post_visibility",
            post_id=old,
            expected_version=1,
            visibility="followers",
        )
        newest = publish(b, home, "second")
        full = space_call(a, reader, "list_posts", limit=2)
        assert [(row["post"]["post_id"], row["text"]) for row in full["items"]] == [
            (newest, "second"),
            (old, "first"),
        ]
        first = space_call(a, reader, "list_posts", limit=1)
        assert first["items"] == full["items"][:1]
        assert first["next_cursor"]
        tail = space_call(a, reader, "list_posts", limit=1, cursor=first["next_cursor"])
        assert tail == {
            "items": full["items"][1:],
            "next_cursor": None,
            "partial": False,
        }

        space_call(
            a,
            reader,
            "set_follow",
            author=author,
            following=False,
            operation_id="unfollow-between-pages",
        )
        after_unfollow = space_call(
            a, reader, "list_posts", limit=1, cursor=first["next_cursor"]
        )
        (locked,) = after_unfollow["items"]
        assert locked == {
            "access": "followers_only",
            "post": tail["items"][0]["post"],
            "author": tail["items"][0]["author"],
            "published_at": tail["items"][0]["published_at"],
            "visibility": "followers",
            "can_follow": True,
        }
        assert after_unfollow["next_cursor"] is None and not after_unfollow["partial"]

        unfollowed = space_call(a, reader, "list_posts", limit=1)
        assert unfollowed["next_cursor"]
        space_call(
            a,
            reader,
            "set_follow",
            author=author,
            following=True,
            operation_id="refollow-between-pages",
        )
        assert (
            space_call(
                a, reader, "list_posts", limit=1, cursor=unfollowed["next_cursor"]
            )
            == tail
        )


def test_square_continuation_keeps_remote_locked_cards_redacted(tmp_path):
    with app_nodes(tmp_path) as (_, (a, b), _, _, _, _, _):
        reader, writer = _login(a, ACCOUNT), _login(b, ACCOUNT)
        author = (ACCOUNT, writer)
        posts = []
        for text in ("private body 1", "private body 2"):
            draft = call(b, author, "create_draft", text=text)["resource_id"]
            call(
                b,
                author,
                "add_image",
                draft_id=draft,
                expected_version=1,
                filename="hidden.png",
                base64=b64encode(png()).decode(),
            )
            posts.append(
                call(b, author, "publish_draft", draft_id=draft, expected_version=2)[
                    "resource_id"
                ]
            )
        public = space_call(a, reader, "list_posts", limit=2)["items"]
        assert [card["post"]["post_id"] for card in public] == posts[::-1]
        assert all(card["text"] and card["images"] for card in public)
        for post_id in posts:
            call(
                b,
                author,
                "update_post_visibility",
                post_id=post_id,
                expected_version=1,
                visibility="followers",
            )
        full = space_call(a, reader, "list_posts", limit=2)
        first = space_call(a, reader, "list_posts", limit=1)
        assert first["next_cursor"]
        second = space_call(
            a, reader, "list_posts", limit=1, cursor=first["next_cursor"]
        )
        cards = first["items"] + second["items"]
        assert cards == full["items"]
        assert [card["post"]["post_id"] for card in cards] == posts[::-1]
        assert not any(page["partial"] for page in (full, first, second))
        assert second["next_cursor"] is None
        for card in cards:
            assert set(card) == {
                "access",
                "post",
                "author",
                "published_at",
                "visibility",
                "can_follow",
            }
            assert card["access"] == "followers_only"
            assert card["visibility"] == "followers" and card["can_follow"]


def test_square_continuation_fills_page_after_removal_and_visibility_loss(tmp_path):
    with app_nodes(tmp_path) as (_, (a, b), _, _, _, _, _):
        ah, bh = _login(a, ACCOUNT), _login(b, ACCOUNT)
        author = (ACCOUNT, bh)
        oldest, older, removed = [
            publish(b, author, text) for text in ("oldest", "older", "deleted")
        ]
        # Enough private entries to consume an entire batch on continuation.
        restricted = [publish(b, author, f"restricted {i}") for i in range(11)]
        newest = publish(b, author, "top")
        first = space_call(a, ah, "list_posts", limit=1)
        assert first["items"][0]["post"]["post_id"] == newest
        call(b, author, "delete_post", post_id=removed)
        for post_id in restricted:
            call(
                b,
                author,
                "update_post_visibility",
                post_id=post_id,
                expected_version=1,
                visibility="private",
            )
        tail = space_call(a, ah, "list_posts", limit=2, cursor=first["next_cursor"])
        assert [item["post"]["post_id"] for item in tail["items"]] == [older, oldest]
        assert not tail["partial"] and tail["next_cursor"] is None
        middle = space_call(a, ah, "list_posts", limit=1, cursor=first["next_cursor"])
        assert middle["items"] == tail["items"][:1]
        assert not middle["partial"] and middle["next_cursor"]
        last = space_call(a, ah, "list_posts", limit=1, cursor=middle["next_cursor"])
        assert last == {
            "items": tail["items"][1:],
            "next_cursor": None,
            "partial": False,
        }
