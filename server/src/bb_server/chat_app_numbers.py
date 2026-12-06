"""Resolve one exact number against the currently authenticated one-hop directory."""

from concurrent.futures import ThreadPoolExecutor
from time import time_ns

from bb_auth_contract import ContractError
from bb_auth_contract.chat_app import DirectoryCandidate, DirectoryResolution
from bb_auth_contract.federation_directory import GroupLookup, UserNumber

from .federation_store import wrong_identity
from .storage import connection


def _matching_card(directory, origin, peer, query):
    if query.kind == "user":
        request = UserNumber(account=query.number)
        card = (
            directory._call(peer, "user-number", request)
            if peer
            else directory.data.user_number(origin.instance_id, request)
        )
        ref, number, name = (
            (card.user, card.account, card.username) if card else (None, None, None)
        )
    else:
        request = GroupLookup(group_number=query.number)
        card = (
            directory._call(peer, "group-number", request)
            if peer
            else directory.data.group_number(origin.instance_id, request)
        )
        ref, number, name = (
            (card.group, card.group_number, card.name) if card else (None, None, None)
        )
    if card is None:
        return None, None, None
    if ref.instance_id != origin.instance_id or number != query.number:
        raise wrong_identity()
    return card, ref, name


def resolve(app, account, query, direct_address):
    directory = app.remote
    viewer = app.viewer(account)
    local, sources = directory._sources()

    def read(source):
        origin, peer = source
        short_id = origin.instance_id[:8]
        generation = None
        observed = time_ns()
        try:
            if peer:
                generation = directory.federation.store.generation(origin.instance_id)
            card, ref, name = _matching_card(directory, origin, peer, query)
            if (
                peer
                and directory.federation.store.generation(origin.instance_id)
                != generation
            ):
                return origin, None, True
        except ContractError:
            if not peer:
                raise
            if generation is None:
                return origin, None, True
            try:
                if (
                    directory.federation.store.generation(origin.instance_id)
                    != generation
                ):
                    return origin, None, True
            except ContractError:
                return origin, None, True
            with connection(app.path) as db:
                row = db.execute(
                    """SELECT candidate FROM federation_number_observations
                       WHERE (kind,number,instance_id,generation)=(?,?,?,?)""",
                    (query.kind, query.number, origin.instance_id, generation),
                ).fetchone()
            cached = row["candidate"] if row else None
            result = (
                DirectoryCandidate.model_validate_json(cached).model_copy(
                    update={"stale": True}
                )
                if cached
                else None
            )
            return origin, result, True
        result = None
        if card is not None:
            if query.kind == "user":
                app.remember_people([card])
                conversation = direct_address(viewer, card)
            else:
                id = app.remember_group(local, ref, card)
                conversation = {"type": "group", "id": id}
            result = DirectoryCandidate(
                ref=ref,
                number=query.number,
                name=name,
                conversation=conversation,
                origin=origin,
                source_label=origin.domain or f"未命名 {short_id}",
                short_instance_id=short_id,
                stale=False,
            )
        if generation is not None:
            # Stale cards support disambiguation, but may lack current access.
            saved = result.model_copy(update={"conversation": None}) if result else None
            with connection(app.path, write=True) as db:
                db.execute(
                    """INSERT INTO federation_number_observations VALUES (?,?,?,?,?,?)
                       ON CONFLICT(kind,number,instance_id,generation) DO UPDATE
                       SET observed_at=excluded.observed_at,candidate=excluded.candidate
                       WHERE excluded.observed_at >= federation_number_observations.observed_at""",
                    (
                        query.kind,
                        query.number,
                        origin.instance_id,
                        generation,
                        observed,
                        saved.model_dump_json() if saved else None,
                    ),
                )
        return origin, result, False

    with ThreadPoolExecutor(max_workers=min(8, len(sources))) as executor:
        replies = list(executor.map(read, sources))
    candidates = [candidate for _, candidate, _ in replies if candidate is not None]
    unavailable = [origin for origin, _, offline in replies if offline]
    return DirectoryResolution(
        candidates=sorted(candidates, key=lambda hit: hit.ref.instance_id),
        multiple=len({hit.ref.instance_id for hit in candidates}) > 1,
        incomplete=bool(unavailable),
        unavailable=unavailable,
    )
