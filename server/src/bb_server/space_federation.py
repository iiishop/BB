"""One-hop Space discovery and source-authorized content."""

import asyncio
import base64
import hashlib
import sqlite3
from concurrent.futures import ThreadPoolExecutor
from uuid import uuid4

from bb_auth_contract import ContractError, ErrorResponse
from bb_auth_contract import space as legacy_space
from bb_auth_contract import space_federation as wire
from bb_auth_contract.federation import PUBLIC_PREFIX, Signed
from bb_auth_contract.federation_chat import ChatDenial
from bb_auth_contract.federation_directory import PeerCall, PeerResult, UserRef
from bb_auth_contract.resource_refs import SpaceCommentRef, SpacePostRef
from fastapi import Depends, Request, Response

from . import os_notification_events, space, space_queries, space_store
from .avatars import etag_matches
from .chat_store import next_event_id
from .federation import sign_payload, signing_bytes, verify_signature
from .federation_directory_store import DirectoryStore
from .federation_peer import PeerExchange
from .federation_tombstones import require_remote_user
from .media_thumbnails import thumbnail
from .storage import connection
from .storage_errors import storage_failure

PEER_PREFIX = PUBLIC_PREFIX + "/space/"
CURSOR_TTL = 300
REPLY_LIMIT = 48 * 1024 * 1024


def _one_hop(read, sources):
    with ThreadPoolExecutor(max_workers=max(1, min(8, len(sources)))) as pool:
        return list(pool.map(read, sources))


class FederatedSpace:
    def __init__(self, federation, media_directory):
        self.federation = federation
        self.path = federation.database
        self.media_directory = media_directory
        self.exchange = PeerExchange(federation)
        self.published_hints = {}
        self.wake = None

    def _call(self, instance, operation, body, generation=None):
        result = self.exchange.call(
            self.federation.store.peer(instance),
            "space/" + operation,
            body,
            wire.SpacePeerAnswer[wire.PEER[operation][1]],
            REPLY_LIMIT,
            generation=generation,
        )
        if result.error:
            space_queries.fail(result.error.status, result.error.code)
        return result.body

    def _actor(self, identity):
        local = self.federation.store.local()[1].instance_id
        with connection(self.path) as db:
            space.authorize(db, identity)
            return DirectoryStore.viewer_card(db, local, identity["account"]).user

    def peers(self):
        store = self.federation.store
        pairs = {}
        for peer in store.status().peers:
            instance = peer.identity.instance_id
            try:
                pairs[instance] = store.generation(instance)
            except ContractError:
                # Pairing can change while reading the active peer list.
                continue
        return pairs

    def _poll_peer(self, source):
        instance, generation = source
        with connection(self.path) as db:
            row = db.execute(
                "SELECT scanned_through FROM space_federation_sources WHERE (instance_id,generation)=(?,?)",
                source,
            ).fetchone()
        after = row["scanned_through"] if row else 0
        try:
            page = self._call(
                instance, "index", wire.SpaceIndexScan(after=after), generation
            )
        except ContractError:
            return False
        seqs = [item.seq for item in page.items]
        if (
            seqs != sorted(set(seqs))
            or any(seq <= after for seq in seqs)
            or (page.scanned_through != (seqs[-1] if seqs else after))
            or (page.has_more and not seqs)
        ):
            return False
        with connection(self.path, write=True) as db:
            current = db.execute(
                "SELECT scanned_through FROM space_federation_sources WHERE (instance_id,generation)=(?,?)",
                source,
            ).fetchone()
            committed = current["scanned_through"] if current else 0
            if committed != after:
                return committed >= page.scanned_through and not page.has_more
            # index_seq marks when the post entered this pair generation’s feed.
            db.executemany(
                """INSERT INTO space_federation_index(
                      instance_id,generation,post_id,published_at,source_seq,revision,public
                   ) VALUES (?,?,?,?,?,?,?)
                   ON CONFLICT(instance_id,generation,post_id) DO UPDATE SET
                     source_seq=excluded.source_seq,
                     revision=excluded.revision, public=excluded.public
                   WHERE excluded.source_seq>space_federation_index.source_seq""",
                [
                    (
                        instance,
                        generation,
                        item.post_id,
                        item.published_at,
                        item.seq,
                        item.revision,
                        int(item.public),
                    )
                    for item in page.items
                ],
            )
            db.execute(
                """INSERT INTO space_federation_sources VALUES (?,?,?)
                   ON CONFLICT(instance_id,generation) DO UPDATE SET
                   scanned_through=max(scanned_through,excluded.scanned_through)""",
                (instance, generation, page.scanned_through),
            )
            timestamp = space_store.now(self.federation.clock)
            for item in page.items:
                db.execute(
                    "INSERT INTO space_federation_events VALUES (?,?,?,?,?,?,?,?)",
                    (
                        next_event_id(db),
                        instance,
                        generation,
                        item.post_id,
                        item.seq,
                        item.revision,
                        int(item.public),
                        timestamp,
                    ),
                )
        return not page.has_more

    def _poll_interaction_notices(self, source):
        instance, generation = source
        with connection(self.path) as db:
            after = self._notification_cursor(db, source)
        try:
            page = self._call(
                instance,
                "interaction-notices",
                wire.SpaceIndexScan(after=after),
                generation,
            )
        except ContractError:
            return
        if not page.items:
            return
        sequences = [item.seq for item in page.items]
        if (
            sequences != sorted(set(sequences))
            or sequences[0] <= after
            or any(
                item.post.instance_id != instance
                or (item.kind == "repost") != (item.original_post_id is not None)
                for item in page.items
            )
        ):
            return
        with connection(self.path, write=True) as db:
            if self._notification_cursor(db, source) != after:
                return
            for item in page.items:
                self._store_interaction_notice(db, source, item)
            db.execute(
                """INSERT INTO space_remote_sources VALUES (?,?,?)
                   ON CONFLICT(instance_id,generation) DO UPDATE SET scanned_through=excluded.scanned_through""",
                (*source, sequences[-1]),
            )

    @staticmethod
    def _store_interaction_notice(db, source, item):
        recipient = db.execute(
            "SELECT account FROM users WHERE federation_id=? AND deleted_at IS NULL",
            (item.recipient_id,),
        ).fetchone()
        if recipient is None:
            return
        account = recipient["account"]
        if (
            item.kind == "repost"
            and not db.execute(
                "SELECT 1 FROM space_posts WHERE id=? AND author=? AND deleted=0",
                (item.original_post_id, account),
            ).fetchone()
        ):
            return
        instance, generation = source
        prior = db.execute(
            """SELECT notice_id FROM space_remote_notices
               WHERE (instance_id,peer_notice_id,account)=(?,?,?)""",
            (instance, item.notice_id, account),
        ).fetchone()
        notice_id = prior["notice_id"] if prior else uuid4().hex
        db.execute(
            """INSERT INTO space_remote_notices VALUES (?,?,?,?,?,?,?,?,?,?)
               ON CONFLICT(instance_id,peer_notice_id,account) DO UPDATE SET
               generation=excluded.generation, active=excluded.active""",
            (
                instance,
                item.notice_id,
                account,
                item.post.post_id,
                item.notice_id if item.kind == "reply" else None,
                item.original_post_id,
                item.kind,
                generation,
                item.active,
                notice_id,
            ),
        )
        action = "update" if prior else "show"
        os_notification_events.publish(
            db,
            account,
            "remote_space",
            notice_id,
            action if item.active else "cancel",
            item.occurred_at,
        )

    @staticmethod
    def _notification_cursor(db, source):
        row = db.execute(
            "SELECT scanned_through FROM space_remote_sources WHERE (instance_id,generation)=(?,?)",
            source,
        ).fetchone()
        return row[0] if row else 0

    def _interaction_notices(self, local, sender, generation, after):
        with connection(self.path) as db:
            rows = db.execute(
                """SELECT n.*,c.deleted AS comment_deleted,p.user_id AS parent_user
                   FROM space_peer_notices n
                   LEFT JOIN space_comment_rows c ON n.kind='reply' AND c.id=n.id
                   LEFT JOIN space_comment_rows p ON p.id=n.parent_id AND p.deleted=0
                   WHERE n.recipient_instance=? AND n.sequence>?
                   ORDER BY n.sequence LIMIT 100""",
                (sender, after),
            ).fetchall()
            items = []
            for row in rows:
                viewer = UserRef(instance_id=sender, user_id=row["recipient_id"])
                active = row["kind"] == "repost" or (
                    row["comment_deleted"] == 0 and row["parent_user"] == viewer.user_id
                )
                if active:
                    active = self._post(db, local, viewer, row["post_id"], generation)[
                        2
                    ]
                items.append(
                    wire.SpacePeerNotice(
                        seq=row["sequence"],
                        recipient_id=viewer.user_id,
                        notice_id=row["id"],
                        kind=row["kind"],
                        post=SpacePostRef(instance_id=local, post_id=row["post_id"]),
                        original_post_id=row["original_post_id"],
                        active=active,
                        occurred_at=row["occurred_at"],
                    )
                )
            return wire.SpacePeerNoticePage(items=items)

    def sync(self):
        sources = list(self.peers().items())
        _one_hop(self._poll_peer, sources)
        _one_hop(self._poll_interaction_notices, sources)
        if not sources:
            return
        with connection(self.path) as db:
            head = db.execute(
                "SELECT coalesce(max(seq),0) FROM space_federation_stream"
            ).fetchone()[0]

        def notify(source):
            instance, generation = source
            if not head or head <= self.published_hints.get(source, 0):
                return
            try:
                self._call(instance, "hint", wire.SpaceIndexHint(head=head), generation)
            except ContractError:
                return
            self.published_hints[source] = head

        self.published_hints = {
            source: self.published_hints.get(source, 0) for source in sources
        }
        _one_hop(notify, sources)

    async def maintain(self, stop, interval, admitted, run):
        loop = asyncio.get_running_loop()
        changed = asyncio.Event()
        self.wake = lambda: loop.call_soon_threadsafe(changed.set)
        try:
            while not stop.is_set():
                try:
                    await asyncio.wait_for(changed.wait(), max(1.0, interval))
                except TimeoutError:
                    pass
                changed.clear()
                if not stop.is_set() and admitted():
                    try:
                        await run(self.sync)
                    except (OSError, sqlite3.Error) as error:
                        storage_failure(error, route="space_federation")
        finally:
            self.wake = None

    def notify_change(self):
        if self.wake is not None:
            self.wake()

    def _cursor(self, key, identity, actor, encoded):
        try:
            data = base64.urlsafe_b64decode(encoded)
            signed = Signed[wire.SpacePageCursor].model_validate_json(data)
            verify_signature(
                identity,
                "space/feed-cursor",
                signed.payload.model_dump(),
                signed.signature,
            )
        except (ValueError, ContractError):
            space_queries.fail(422, "invalid_cursor")
        if (
            signed.payload.viewer != actor
            or signed.payload.expires_at <= self.federation.clock()
        ):
            space_queries.fail(422, "invalid_cursor")
        return signed.payload

    def _feed(self, actor, query):
        key, identity, _ = self.federation.store.local()
        current_pairs = self.peers()
        fresh = query.cursor is None
        if fresh:
            pairs, before = current_pairs, ("\U0010ffff", "f" * 64, "z")
            expires = int(self.federation.clock()) + CURSOR_TTL
        else:
            cursor = self._cursor(key, identity, actor, query.cursor)
            local_head, index_head = cursor.local_head, cursor.index_head
            pairs, before, expires = cursor.pairs, cursor.before, cursor.expires_at
        sources = {
            instance: generation
            for instance, generation in pairs.items()
            if current_pairs.get(instance) == generation
        }
        complete = _one_hop(self._poll_peer, list(sources.items()))
        partial = pairs != current_pairs or not all(complete)
        if fresh:
            with connection(self.path) as db:
                local_head = db.execute(
                    "SELECT coalesce(max(seq),0) FROM space_posts"
                ).fetchone()[0]
                index_head = db.execute(
                    "SELECT coalesce(max(index_seq),0) FROM space_federation_index"
                ).fetchone()[0]
        local = actor.instance_id

        def read(batch):
            instance, ids = batch
            try:
                body = wire.SpacePostBatch(viewer=actor, posts=ids, square=True)
                response = (
                    self._source(local, "posts", body, "local")
                    if instance == local
                    else self._call(instance, "posts", body, sources[instance])
                )
                cards = {}
                for card in response.items:
                    if (
                        card.post.instance_id != instance
                        or card.post.post_id not in ids
                        or card.author.user.instance_id != instance
                        or card.post.post_id in cards
                    ):
                        return instance, None
                    cards[card.post.post_id] = card
                return instance, cards
            except ContractError:
                if instance == local:
                    raise
                return instance, None

        items = []
        selected_tail = before
        failed_sources = set()
        has_more = False
        batch_size = max(10, query.limit)
        # Bound the number of peer reads even if a stale index is mostly hidden.
        for _ in range(8):
            with connection(self.path) as db:
                db.create_function(
                    "active_space_source",
                    2,
                    lambda i, g: int(i not in failed_sources and sources.get(i) == g),
                    deterministic=True,
                )
                rows = db.execute(
                    """SELECT * FROM (
                         SELECT created_at AS published_at,? AS instance_id,id AS post_id FROM space_posts
                           WHERE seq<=? AND deleted=0 AND visibility IN ('public','followers')
                         UNION ALL
                         SELECT published_at,instance_id,post_id FROM space_federation_index
                           WHERE index_seq<=? AND active_space_source(instance_id,generation)
                       ) WHERE (published_at,instance_id,post_id)<(?,?,?)
                       ORDER BY published_at DESC,instance_id DESC,post_id DESC LIMIT ?""",
                    (local, local_head, index_head, *before, batch_size),
                ).fetchall()
            by_source = {}
            for row in rows:
                by_source.setdefault(row["instance_id"], []).append(row["post_id"])
            results = dict(_one_hop(read, list(by_source.items())))
            failed_sources.update(
                source for source, cards in results.items() if cards is None
            )
            for row in rows:
                before = tuple(row)
                cards = results[row["instance_id"]]
                card = cards.get(row["post_id"]) if cards is not None else None
                # The source returns the approved Square card for every page.
                if card is None:
                    continue
                if len(items) == query.limit:
                    has_more = True
                    break
                items.append(card)
                selected_tail = before
            if has_more or len(rows) < batch_size:
                break
        else:
            has_more = True
            selected_tail = before
            partial = True

        next_cursor = None
        if has_more:
            cursor = wire.SpacePageCursor(
                viewer=actor,
                local_head=local_head,
                index_head=index_head,
                pairs=pairs,
                before=selected_tail,
                expires_at=expires,
            )
            signed = sign_payload(key, "space/feed-cursor", cursor)
            next_cursor = base64.urlsafe_b64encode(
                signed.model_dump_json().encode()
            ).decode()
        return wire.SpaceFeedPage(
            items=self._references(actor, items),
            next_cursor=next_cursor,
            partial=partial or bool(failed_sources),
        )

    def receive(self, operation, signed):
        purpose = "space/" + operation
        key, local = self.exchange.authenticate(purpose, signed)
        call = signed.payload
        body = call.body
        # This route is terminal at the authoritative instance. No handler
        # forwards a signed viewer identity or follows a third-party reference.
        if (
            operation not in ("index", "hint", "interaction-notices")
            and body.viewer.instance_id != call.sender
        ):
            space_queries.fail(403, "wrong_identity")
        target = getattr(body, "post", None) or getattr(body, "author", None)
        if target is not None and target.instance_id != local:
            space_queries.fail(404, "not_found")
        model = wire.SpacePeerAnswer[wire.PEER[operation][1]]
        try:
            if operation == "hint":
                if self.wake is not None:
                    self.wake()
                result = model(body=wire.SpaceHintReceipt())
            elif operation == "interaction-notices":
                result = model(
                    body=self._interaction_notices(
                        local, call.sender, call.generation, body.after
                    )
                )
            else:
                result = model(
                    body=self._source(local, operation, body, call.generation)
                )
        except ContractError as error:
            if error.status not in (403, 404, 409, 422):
                raise
            result = model(
                error=ChatDenial(status=error.status, code=error.body["error"]["code"])
            )
        return self.exchange.reply(key, purpose, call, result, model)

    def _source(self, local, operation, body, generation):
        with connection(
            self.path, write=operation in ("set-follow", "set-like", "create-comment")
        ) as db:
            if operation == "index":
                rows = db.execute(
                    """SELECT seq,post_id,published_at,revision,public
                       FROM space_federation_stream WHERE seq>? ORDER BY seq LIMIT 101""",
                    (body.after,),
                ).fetchall()
                return wire.SpaceIndexPage(
                    items=[
                        {**dict(row), "public": bool(row["public"])}
                        for row in rows[:100]
                    ],
                    scanned_through=rows[min(len(rows), 100) - 1]["seq"]
                    if rows
                    else body.after,
                    has_more=len(rows) > 100,
                )
            self._require_viewer(db, local, body.viewer)
            if operation == "posts":
                return wire.SpacePostCards(
                    items=[
                        card
                        for post_id in body.posts
                        if (
                            card := self._card(
                                db, local, body.viewer, post_id, generation, body.square
                            )
                        )
                        is not None
                    ]
                )
            if operation in ("get-follow", "set-follow"):
                return self._follow(db, local, operation, body, generation)
            if operation == "set-like":
                return self._like(db, local, body, generation)
            if operation == "create-comment":
                return self._comment_create(db, local, body, generation)
            if operation == "list-comments":
                return self._comments(db, local, body, generation)
            if operation == "reference":
                return self._reference(db, local, body, generation)
            row = self._image(db, local, body, generation)
            if body.variant == "thumb":
                source, _ = thumbnail(self.media_directory, row["blob"])
                mime = "image/jpeg"
            else:
                source, mime = self.media_directory / row["blob"], row["mime"]
            try:
                data = source.read_bytes()
            except FileNotFoundError:
                space_queries.fail(404, "not_found")
        return wire.SpaceImageBytes(
            **body.model_dump(exclude={"viewer"}),
            mime_type=mime,
            digest=hashlib.sha256(data).hexdigest(),
            base64=base64.b64encode(data).decode("ascii"),
        )

    @staticmethod
    def _require_viewer(db, local, viewer):
        if viewer.instance_id == local:
            row = db.execute(
                "SELECT 1 FROM users WHERE federation_id=? AND deleted_at IS NULL",
                (viewer.user_id,),
            ).fetchone()
            if row is None:
                space_queries.fail(404, "not_found")
        else:
            require_remote_user(db, viewer)

    @staticmethod
    def _relation(db, local, viewer, writer, generation):
        if viewer.instance_id == local:
            row = db.execute(
                """SELECT f.target_account IS NOT NULL AS active, coalesce(v.revision,0) AS revision
                   FROM users u LEFT JOIN space_follows f ON f.account=u.account AND f.target_account=?
                   LEFT JOIN space_follow_versions v ON v.account=u.account WHERE u.federation_id=?""",
                (writer["account"], viewer.user_id),
            ).fetchone()
            return bool(row and row["active"]), row["revision"] if row else 0
        row = db.execute(
            """SELECT active,revision,generation FROM space_federation_follows
               WHERE (follower_instance,follower_id,author_id)=(?,?,?)""",
            (viewer.instance_id, viewer.user_id, writer["federation_id"]),
        ).fetchone()
        return bool(row and row["active"] and row["generation"] == generation), row[
            "revision"
        ] if row else 0

    def _post(self, db, local, viewer, post_id, generation):
        row = db.execute(
            """SELECT p.*,u.account,u.username,u.federation_id FROM space_posts p
               JOIN users u ON u.account=p.author WHERE p.id=? AND p.deleted=0
                AND u.deleted_at IS NULL""",
            (post_id,),
        ).fetchone()
        if row is None:
            return None, False, False
        following = self._relation(db, local, viewer, row, generation)[0]
        self_post = (
            viewer.instance_id == local and viewer.user_id == row["federation_id"]
        )
        allowed = (
            self_post
            or row["visibility"] == "public"
            or (following and row["visibility"] == "followers")
        )
        return row, following, allowed

    def _card(self, db, local, viewer, post_id, generation, square):
        row, following, allowed = self._post(db, local, viewer, post_id, generation)
        if row is None or (
            not allowed and (not square or row["visibility"] != "followers")
        ):
            return None
        ref = SpacePostRef(instance_id=local, post_id=post_id)
        author = wire.SpaceAuthor(
            user=UserRef(instance_id=local, user_id=row["federation_id"]),
            username=row["username"],
        )
        if not allowed:
            return wire.SpaceLockedCard(
                post=ref, author=author, published_at=row["created_at"], can_follow=True
            )
        like_count = space_queries.count(db, "space_like_rows", post_id)
        liked = db.execute(
            """SELECT 1 FROM space_like_rows WHERE post_id=? AND user_id=?
               AND coalesce(instance_id,?)=? LIMIT 1""",
            (post_id, viewer.user_id, local, viewer.instance_id),
        ).fetchone()
        images = db.execute(
            "SELECT id AS image_id,filename,mime AS mime_type,size AS byte_size FROM space_images WHERE post_id=? ORDER BY position,id",
            (post_id,),
        ).fetchall()
        remote_reference = db.execute(
            "SELECT source_instance,source_post_id FROM space_federation_references WHERE post_id=?",
            (post_id,),
        ).fetchone()
        reference = (
            SpacePostRef(
                instance_id=remote_reference["source_instance"],
                post_id=remote_reference["source_post_id"],
            )
            if remote_reference
            else SpacePostRef(instance_id=local, post_id=row["reference_id"])
            if row["reference_id"]
            else None
        )
        return wire.SpaceReadableCard(
            post=ref,
            author=author,
            published_at=row["created_at"],
            visibility=row["visibility"],
            following=following,
            version=row["version"],
            text=row["text"],
            images=[dict(image) for image in images],
            liked=bool(liked),
            like_count=like_count,
            reference=reference,
        )

    def _once(self, db, body, generation, operation, result_type, mutate):
        key = (body.viewer.instance_id, body.viewer.user_id, body.operation_id)
        digest = hashlib.sha256(
            signing_bytes(
                "space/" + operation,
                {
                    "body": body.model_dump(exclude={"author_name"}),
                    "generation": generation,
                },
            )
        ).hexdigest()
        old = db.execute(
            """SELECT request_hash,result FROM space_federation_operations
               WHERE (actor_instance,actor_id,operation_id)=(?,?,?)""",
            key,
        ).fetchone()
        if old:
            if old["request_hash"] != digest:
                space_queries.fail(409, "idempotency_conflict")
            return result_type.model_validate_json(old["result"])
        result = mutate()
        db.execute(
            "INSERT INTO space_federation_operations VALUES (?,?,?,?,?)",
            (*key, digest, result.model_dump_json()),
        )
        return result

    def _follow(self, db, local, operation, body, generation):
        writer = db.execute(
            "SELECT account,federation_id FROM users WHERE federation_id=? AND deleted_at IS NULL",
            (body.author.user_id,),
        ).fetchone()
        if not writer or body.viewer == body.author:
            space_queries.fail(404, "not_found")
        current, revision = self._relation(db, local, body.viewer, writer, generation)
        if operation == "get-follow":
            return wire.SpaceFollowReceipt(
                author=body.author, following=current, revision=revision
            )

        def mutate():
            version = revision + (current != body.following)
            if body.viewer.instance_id == local:
                account = db.execute(
                    "SELECT account FROM users WHERE federation_id=?",
                    (body.viewer.user_id,),
                ).fetchone()[0]
                space_store.set_follow(
                    db,
                    account,
                    legacy_space.SetFollow(
                        target_account=writer["account"], following=body.following
                    ),
                    space_store.now(self.federation.clock),
                )
            else:
                db.execute(
                    """INSERT INTO space_federation_follows VALUES (?,?,?,?,?,?)
                       ON CONFLICT(follower_instance,follower_id,author_id) DO UPDATE
                       SET generation=excluded.generation,active=excluded.active,revision=excluded.revision""",
                    (
                        body.viewer.instance_id,
                        body.viewer.user_id,
                        body.author.user_id,
                        generation,
                        int(body.following),
                        version,
                    ),
                )
                if current != body.following:
                    space_store.follow_notification(
                        db,
                        space_store.now(self.federation.clock),
                        writer["account"],
                        body.viewer.instance_id,
                        body.viewer.user_id,
                        generation,
                        body.following,
                    )
            return wire.SpaceFollowReceipt(
                author=body.author, following=body.following, revision=version
            )

        return self._once(
            db, body, generation, operation, wire.SpaceFollowReceipt, mutate
        )

    def _like(self, db, local, body, generation):
        post, _, allowed = self._post(
            db, local, body.viewer, body.post.post_id, generation
        )
        if not allowed:
            space_queries.fail(404, "not_found")

        def mutate():
            timestamp = space_store.now(self.federation.clock)
            if body.viewer.instance_id == local:
                account = db.execute(
                    "SELECT account FROM users WHERE federation_id=?",
                    (body.viewer.user_id,),
                ).fetchone()[0]
                space_store.set_like(db, timestamp, post, account, body.liked)
            else:
                actor = (body.viewer.instance_id, body.viewer.user_id)
                prior = db.execute(
                    """SELECT active FROM space_federation_likes
                       WHERE (post_id,actor_instance,actor_id)=(?,?,?)""",
                    (post["id"], *actor),
                ).fetchone()
                if bool(prior and prior[0]) != body.liked:
                    db.execute(
                        """INSERT INTO space_federation_likes(post_id,actor_instance,actor_id,active)
                           VALUES (?,?,?,?) ON CONFLICT(post_id,actor_instance,actor_id)
                           DO UPDATE SET active=excluded.active""",
                        (post["id"], *actor, int(body.liked)),
                    )
                    space_store.like_changed(
                        db,
                        timestamp,
                        post,
                        None,
                        new=body.liked and prior is None,
                        remote_actor=actor,
                    )
            return wire.SpaceLikeReceipt(post=body.post, liked=body.liked)

        return self._once(
            db, body, generation, "set-like", wire.SpaceLikeReceipt, mutate
        )

    @staticmethod
    def _comment_author(local, row):
        return wire.SpaceAuthor(
            user=UserRef(
                instance_id=row["instance_id"] or local, user_id=row["user_id"]
            ),
            username=row["username"],
        )

    def _comment_view(self, local, post, row, parent):
        return wire.SpaceComment(
            post=post,
            comment=SpaceCommentRef(
                instance_id=local, post_id=post.post_id, comment_id=row["id"]
            ),
            author=self._comment_author(local, row),
            root_id=row["root_id"],
            reply_to=row["reply_to_id"],
            reply_to_author=self._comment_author(local, parent) if parent else None,
            text=row["text"],
            created_at=row["created_at"],
        )

    def _comment_create(self, db, local, body, generation):
        post, _, allowed = self._post(
            db, local, body.viewer, body.post.post_id, generation
        )
        if not allowed:
            space_queries.fail(404, "not_found")
        if not body.text.strip():
            space_queries.fail(422, "validation_error")

        def mutate():
            comment_id = uuid4().hex
            parent = space_store.comment_parent(db, post["id"], body.reply_to)
            root_id = parent["root_id"] if parent else comment_id
            timestamp = space_store.now(self.federation.clock)
            actor = (body.viewer.instance_id, body.viewer.user_id)
            account = None
            if body.viewer.instance_id == local:
                account = db.execute(
                    "SELECT account FROM users WHERE federation_id=?",
                    (body.viewer.user_id,),
                ).fetchone()[0]
                db.execute(
                    "INSERT INTO space_comments VALUES (?,?,?,?,?,?,?,0)",
                    (
                        comment_id,
                        post["id"],
                        account,
                        timestamp,
                        body.text,
                        root_id,
                        body.reply_to,
                    ),
                )
            else:
                db.execute(
                    """INSERT INTO space_federation_comments(
                         id,post_id,actor_instance,actor_id,username,root_id,parent_id,created_at,text
                       ) VALUES (?,?,?,?,?,?,?,?,?)""",
                    (
                        comment_id,
                        post["id"],
                        *actor,
                        body.author_name,
                        root_id,
                        body.reply_to,
                        timestamp,
                        body.text,
                    ),
                )
            space_store.comment_notification(
                db,
                timestamp,
                local,
                post,
                comment_id,
                parent,
                account,
                remote_actor=actor if account is None else None,
                actor_name=body.author_name if account is None else None,
            )
            space_store.post_event(db, timestamp, post)
            row = db.execute(
                "SELECT * FROM space_comment_rows WHERE post_id=? AND id=?",
                (post["id"], comment_id),
            ).fetchone()
            return self._comment_view(local, body.post, row, parent)

        return self._once(
            db, body, generation, "create-comment", wire.SpaceComment, mutate
        )

    def _comments(self, db, local, body, generation):
        _, _, allowed = self._post(
            db, local, body.viewer, body.post.post_id, generation
        )
        if not allowed:
            space_queries.fail(404, "not_found")
        rows = db.execute(
            """SELECT * FROM space_comment_rows WHERE post_id=?
               AND ((? IS NULL AND reply_to_id IS NULL) OR (root_id=? AND reply_to_id IS NOT NULL))
               AND (created_at,id)>(?,?) ORDER BY created_at,id LIMIT ?""",
            (
                body.post.post_id,
                body.root_id,
                body.root_id,
                *(body.after or ("", "")),
                body.limit + 1,
            ),
        ).fetchall()
        page = rows[: body.limit]
        parents = {}
        if body.root_id is not None and page:
            parent_ids = sorted({row["reply_to_id"] for row in page})
            placeholders = ",".join("?" for _ in parent_ids)
            parents = {
                row["id"]: row
                for row in db.execute(
                    f"SELECT * FROM space_comment_rows WHERE post_id=? AND id IN ({placeholders})",
                    (body.post.post_id, *parent_ids),
                )
            }
        return wire.SpaceCommentPage(
            items=[
                self._comment_view(
                    local, body.post, row, parents.get(row["reply_to_id"])
                )
                for row in page
            ],
            next_cursor=(page[-1]["created_at"], page[-1]["id"])
            if len(rows) > body.limit
            else None,
        )

    def _reference(self, db, local, body, generation):
        row, _, allowed = self._post(
            db, local, body.viewer, body.post.post_id, generation
        )
        if row is None:
            return wire.SpaceReferenceView(
                access="unavailable", message=None, text=None, images=[]
            )
        if not allowed:
            return wire.SpaceReferenceView(
                access="restricted",
                message="原帖收紧了可见范围",
                text=None,
                images=[],
            )
        card = self._card(db, local, body.viewer, body.post.post_id, generation, False)
        return wire.SpaceReferenceView(
            access="readable",
            message=None,
            text=card.text[:240],
            images=card.images[:1],
        )

    def _references(self, actor, items):
        refs = {
            (card.reference.instance_id, card.reference.post_id): card.reference
            for card in items
            if isinstance(card, wire.SpaceReadableCard) and card.reference
        }

        def lookup(ref):
            try:
                result = self._dispatch(
                    actor,
                    ref.instance_id,
                    "reference",
                    wire.SpaceReferenceLookup(viewer=actor, post=ref),
                )
            except ContractError:
                result = wire.SpaceReferenceView(
                    access="unavailable", message=None, text=None, images=[]
                )
            return (ref.instance_id, ref.post_id), result

        previews = dict(_one_hop(lookup, list(refs.values())))
        return [
            card.model_copy(
                update={
                    "reference_preview": previews[
                        (card.reference.instance_id, card.reference.post_id)
                    ]
                }
            )
            if isinstance(card, wire.SpaceReadableCard) and card.reference
            else card
            for card in items
        ]

    def _repost(self, identity, actor, payload):
        class BoundRepost(wire.SpaceRepost, wire.SpaceViewer):
            pass

        operation = BoundRepost(viewer=actor, **payload.model_dump())
        key = (actor.instance_id, actor.user_id, payload.operation_id)
        with connection(self.path) as db:
            previous = db.execute(
                "SELECT 1 FROM space_federation_operations WHERE (actor_instance,actor_id,operation_id)=(?,?,?)",
                key,
            ).fetchone()
        original = payload.original
        original_author = None
        if previous is None:
            visible = self._dispatch(
                actor,
                original.instance_id,
                "posts",
                wire.SpacePostBatch(viewer=actor, posts=[original.post_id]),
            )
            if (
                len(visible.items) != 1
                or visible.items[0].post != original
                or visible.items[0].visibility != "public"
            ):
                space_queries.fail(404, "not_found")
            original_author = visible.items[0].author.user
        with connection(self.path, write=True) as db:
            space.authorize(db, identity)

            def mutate():
                now = space_store.now(self.federation.clock)
                id = uuid4().hex
                db.execute(
                    """INSERT INTO space_posts(id,author,created_at,text,seq,visibility)
                       VALUES (?,?,?,?,(SELECT coalesce(max(seq),0)+1 FROM space_posts),?)""",
                    (id, identity["account"], now, payload.text, payload.visibility),
                )
                db.execute(
                    "INSERT INTO space_federation_references VALUES (?,?,?)",
                    (id, payload.original.instance_id, payload.original.post_id),
                )
                space_store.post_event(
                    db,
                    now,
                    {
                        "id": id,
                        "author": identity["account"],
                        "visibility": payload.visibility,
                    },
                )
                if original_author is not None and original_author != actor:
                    if original_author.instance_id == actor.instance_id:
                        recipient = db.execute(
                            "SELECT account FROM users WHERE federation_id=? AND deleted_at IS NULL",
                            (original_author.user_id,),
                        ).fetchone()
                        if recipient:
                            space_store.notify(
                                db,
                                now,
                                "repost",
                                identity["account"],
                                recipient["account"],
                                original.post_id,
                                target_post_id=id,
                            )
                    elif original_author.instance_id == original.instance_id:
                        space_store.peer_notice(
                            db,
                            now,
                            "repost",
                            id,
                            id,
                            (original_author.instance_id, original_author.user_id),
                            original_post_id=original.post_id,
                        )
                return wire.SpaceRepostReceipt(
                    post=SpacePostRef(instance_id=actor.instance_id, post_id=id),
                    original=payload.original,
                )

            return self._once(
                db, operation, "local", "repost", wire.SpaceRepostReceipt, mutate
            )

    def _image(self, db, local, body, generation):
        _, _, allowed = self._post(
            db, local, body.viewer, body.post.post_id, generation
        )
        if not allowed:
            space_queries.fail(404, "not_found")
        row = db.execute(
            "SELECT * FROM space_images WHERE (post_id,id)=(?,?)",
            (body.post.post_id, body.image_id),
        ).fetchone()
        if row is None:
            space_queries.fail(404, "not_found")
        return row

    def _dispatch(self, actor, target, operation, body):
        if target == actor.instance_id:
            return self._source(target, operation, body, "local")
        return self._call(target, operation, body)

    def execute(self, identity, action, payload):
        actor = self._actor(identity)
        if action == "list_posts":
            return self._feed(actor, payload)
        if action == "repost":
            return self._repost(identity, actor, payload)
        if action == "get_post":
            body = wire.SpacePostBatch(viewer=actor, posts=[payload.post.post_id])
            result = self._dispatch(actor, payload.post.instance_id, "posts", body)
            if any(card.post != payload.post for card in result.items):
                space_queries.fail(502, "invalid_federation_response")
            return result.model_copy(
                update={"items": self._references(actor, result.items)}
            )
        definitions = {
            "get_follow": ("get-follow", wire.SpacePeerFollowLookup),
            "set_follow": ("set-follow", wire.SpacePeerFollowChange),
            "set_like": ("set-like", wire.SpacePeerLikeChange),
            "create_comment": ("create-comment", wire.SpacePeerCommentCreate),
            "list_comments": ("list-comments", wire.SpacePeerCommentList),
            "get_image": ("image", wire.SpacePeerImage),
        }
        operation, model = definitions[action]
        target = getattr(payload, "author", None) or payload.post
        fields = payload.model_dump()
        if action == "create_comment":
            with connection(self.path) as db:
                fields["author_name"] = DirectoryStore.viewer_card(
                    db, actor.instance_id, identity["account"]
                ).username
        result = self._dispatch(
            actor, target.instance_id, operation, model(viewer=actor, **fields)
        )
        if action == "list_comments":
            if any(
                comment.post != target
                or comment.comment.instance_id != target.instance_id
                or comment.comment.post_id != target.post_id
                for comment in result.items
            ):
                space_queries.fail(502, "invalid_federation_response")
            return result
        actual = (
            result.author if action in ("get_follow", "set_follow") else result.post
        )
        if actual != target or (
            action == "get_image"
            and (
                result.image_id != payload.image_id or result.variant != payload.variant
            )
        ):
            space_queries.fail(502, "invalid_federation_response")
        if action == "set_follow" and target.instance_id != actor.instance_id:
            with connection(self.path, write=True) as db:
                space.authorize(db, identity)
                db.execute(
                    """INSERT INTO federation_account_events VALUES (?,?,?,?,?)
                       ON CONFLICT(account,operation_id) DO NOTHING""",
                    (
                        next_event_id(db),
                        identity["account"],
                        payload.operation_id,
                        wire.ProfileFederationEvent(
                            event_id=0,
                            occurred_at="",
                            type="space.follow_changed",
                            resource=result.author,
                            revision=result.revision,
                        ).model_dump_json(
                            exclude={"event_id", "version", "occurred_at"}
                        ),
                        space_store.now(self.federation.clock),
                    ),
                )
        if action == "get_image":
            try:
                data = base64.b64decode(result.base64, validate=True)
            except ValueError:
                space_queries.fail(502, "invalid_federation_response")
            if hashlib.sha256(data).hexdigest() != result.digest:
                space_queries.fail(502, "invalid_federation_response")
        return result


def install(app, service, current_session, no_query):
    auth = Depends(current_session)
    errors = {
        code: {"model": ErrorResponse}
        for code in (401, 403, 404, 409, 422, 502, 503, 504)
    }

    def client(action, request_model):
        def endpoint(
            payload: request_model,
            request: Request,
            response: Response,
            identity=auth,
        ):
            response.headers["Cache-Control"] = "private, no-store"
            result = service.execute(identity, action, payload)
            if action == "get_image":
                etag = '"' + result.digest + '"'
                headers = {
                    "ETag": etag,
                    "Cache-Control": "private, no-store",
                    "Vary": "Authorization",
                }
                if etag_matches(request.headers.get("if-none-match"), etag):
                    return Response(status_code=304, headers=headers)
                response.headers.update(headers)
            return result

        endpoint.__name__ = "space_federated_" + action
        return endpoint

    def peer(operation, input_type):
        model = Signed[PeerCall[input_type]]

        def endpoint(payload: model, response: Response):
            response.headers["Cache-Control"] = "no-store"
            return service.receive(operation, payload)

        endpoint.__name__ = "space_peer_" + operation.replace("-", "_")
        return endpoint

    for action, (request, result) in wire.CLIENT.items():
        app.add_api_route(
            wire.PREFIX + "/" + action,
            client(action, request),
            methods=["POST"],
            response_model=result,
            responses={**errors, 304: {"description": "ETag matched"}}
            if action == "get_image"
            else errors,
            dependencies=[Depends(no_query)],
        )
    for operation, (request, result) in wire.PEER.items():
        app.add_api_route(
            PEER_PREFIX + operation,
            peer(operation, request),
            methods=["POST"],
            response_model=Signed[PeerResult[wire.SpacePeerAnswer[result]]],
            responses=errors,
            openapi_extra={"security": []},
            dependencies=[Depends(no_query)],
        )
