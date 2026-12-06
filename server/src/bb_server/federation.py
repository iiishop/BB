"""Exchange endpoint proofs and apply administrator-approved federation changes."""

import hashlib
import http.client
import secrets
import socket
from contextlib import nullcontext
from secrets import token_hex

from bb_auth_contract import ContractError, ErrorResponse
from bb_auth_contract.federation import (
    ADMIN_PREFIX,
    BODY_LIMIT,
    PUBLIC_PREFIX,
    Acceptance,
    BindDomain,
    BindingChallenge,
    BindingNotice,
    BindingProof,
    ConfirmInvitation,
    FederationBindingEvents,
    FederationStatus,
    InstanceBinding,
    Invitation,
    PairReceipt,
    PairRevocation,
    PeerEndpoint,
    PeerQueueCount,
    PeerQueueCounts,
    PeerSelector,
    Receipt,
    Signed,
    instance_id,
    signing_bytes,
)
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
from fastapi import Depends, Query, Response
from pydantic import ValidationError

from bb_server.federation_store import (
    FederationStore,
    binding_conflict,
    conflict,
    wrong_identity,
)
from bb_server.public_challenge import (
    InstanceVerifier,
    PinnedHTTPS,
    directory_for,
    public_addresses,
)
from bb_server.public_cloud import PublicFailure
from bb_server.storage import connection

_PROOF = PUBLIC_PREFIX + "/proof"
_ACCEPT = PUBLIC_PREFIX + "/accept"
_REBIND = PUBLIC_PREFIX + "/rebind"
_UNPAIR = PUBLIC_PREFIX + "/unpair"
_NO_STORE = {"Cache-Control": "no-store"}
_PUBLIC_AUTH = {"security": []}
_ERRORS = {
    code: {"model": ErrorResponse} for code in (403, 404, 409, 413, 422, 502, 503)
}
_INVITE_LIFETIME = 3600


def _sign(key, purpose, data):
    return key.sign(signing_bytes(purpose, data)).hex()


def verify_signature(identity, purpose, data, signature):
    key = bytes.fromhex(identity.public_key)
    if identity.instance_id != instance_id(key):
        raise wrong_identity()
    try:
        Ed25519PublicKey.from_public_bytes(key).verify(
            bytes.fromhex(signature), signing_bytes(purpose, data)
        )
    except InvalidSignature:
        raise wrong_identity() from None


def sign_payload(key, purpose, payload):
    return Signed[type(payload)](
        payload=payload, signature=_sign(key, purpose, payload.model_dump())
    )


def payload_digest(purpose, payload):
    return hashlib.sha256(signing_bytes(purpose, payload.model_dump())).hexdigest()


def _receipt(key, purpose, payload, *, generation=None):
    data = {"request_digest": payload_digest(purpose, payload)}
    if generation not in (None, "legacy"):
        data["generation"] = generation
    response_type = Receipt if generation is None else PairReceipt
    return response_type(**data, signature=_sign(key, purpose + "-receipt", data))


def _verify_receipt(identity, purpose, payload, receipt):
    data = {"request_digest": payload_digest(purpose, payload)}
    if isinstance(receipt, PairReceipt) and receipt.generation != "legacy":
        data["generation"] = receipt.generation
    if not secrets.compare_digest(receipt.request_digest, data["request_digest"]):
        raise wrong_identity()
    verify_signature(identity, purpose + "-receipt", data, receipt.signature)


def _unreachable():
    return ContractError(
        502, "federation_https_unverified", "无法通过 HTTPS 验证实例入口"
    )


class VerifiedPeerConflict(ContractError):
    def __init__(self, observed):
        super().__init__(409, "instance_identity_mismatch", "实例身份或签名与预期不符")
        self.observed = observed


class FederationHTTPS:
    """Verify HTTPS directly with DNS pinning. Requests and callbacks use fixed paths."""

    def __init__(self, *, resolver=socket.getaddrinfo, connect=PinnedHTTPS):
        self.resolver = resolver
        self.connect = connect

    def verifier(self, database, port):
        return InstanceVerifier(
            directory_for(database),
            port,
            resolver=self.resolver,
            public_connection=self.connect,
        )

    def post(
        self,
        domain,
        path,
        payload,
        response_type,
        *,
        response_limit=BODY_LIMIT,
        missing_code=None,
    ):
        refused = False
        all_missing = True
        try:
            addresses = public_addresses(domain, self.resolver)
        except PublicFailure:
            raise _unreachable() from None
        for address in addresses:
            connection = self.connect(domain, address)
            try:
                connection.request(
                    "POST",
                    path,
                    body=payload.model_dump_json().encode("utf-8"),
                    headers={"Content-Type": "application/json", **_NO_STORE},
                )
                response = connection.getresponse()
                all_missing = all_missing and response.status == 404
                if response.status != 200:
                    if response.status in (403, 409):
                        refused = True
                    continue
                body = response.read(response_limit + 1)
                if len(body) <= response_limit:
                    return response_type.model_validate_json(body)
            except (OSError, http.client.HTTPException, ValidationError):
                all_missing = False
                continue
            finally:
                connection.close()
        if all_missing and missing_code:
            raise ContractError(426, missing_code, "对方实例不支持语音通话")
        if refused:
            raise conflict("peer_rejected", "对方实例拒绝确认请求")
        raise _unreachable()

    def prove(self, domain, expected_id):
        challenge = BindingChallenge(domain=domain, nonce=token_hex(32))
        proof = self.post(domain, _PROOF, challenge, BindingProof)
        if proof.nonce != challenge.nonce or proof.binding.domain != domain:
            raise wrong_identity()
        verify_signature(
            proof.binding.identity,
            "proof",
            proof.model_dump(exclude={"signature"}),
            proof.signature,
        )
        if proof.binding.identity.instance_id != expected_id:
            raise VerifiedPeerConflict(proof.binding)
        return proof.binding


class Federation:
    def __init__(self, database, clock, https=None):
        self.database = database
        self.clock = clock
        self.store = FederationStore(database)
        self.https = https or FederationHTTPS()

    def _bound(self):
        key, _, binding = self.store.local()
        if binding is None:
            raise conflict("instance_unbound", "请先绑定本实例的 HTTPS 域名")
        return key, binding

    def binding_proof(self, challenge):
        key, _, binding = self.store.local()
        if binding is None or challenge.domain != binding.domain:
            raise ContractError(404, "binding_not_found", "该域名未绑定本实例")
        data = {"binding": binding.model_dump(), "nonce": challenge.nonce}
        return BindingProof(**data, signature=_sign(key, "proof", data))

    def bind(self, draft, port):
        _, _, current = self.store.local()
        if (current.revision if current else 0) != draft.expected_revision:
            raise binding_conflict()
        try:
            self.https.verifier(self.database, port).verify(draft.domain)
        except PublicFailure:
            raise _unreachable() from None
        return self.store.bind(draft)

    def invite(self, target):
        _, own = self._bound()
        if (
            target.instance_id == own.identity.instance_id
            or target.domain == own.domain
        ):
            raise conflict("self_pairing", "不能与本实例配对")
        recipient = self.https.prove(target.domain, target.instance_id)
        now = self.clock()
        key, invite = self.store.create_invitation(
            own, recipient, now, int(now) + _INVITE_LIFETIME
        )
        return sign_payload(key, "invite", invite)

    def confirm(self, confirmation):
        key, own = self._bound()
        signed = confirmation.invitation
        invite = signed.payload
        if (
            invite.recipient_id != own.identity.instance_id
            or invite.issuer.identity.instance_id == own.identity.instance_id
        ):
            raise ContractError(403, "invitation_rejected", "实例邀请与接受方不匹配")
        verify_signature(
            invite.issuer.identity, "invite", invite.model_dump(), signed.signature
        )
        issuer = self.https.prove(
            confirmation.issuer_domain or invite.issuer.domain,
            invite.issuer.identity.instance_id,
        )
        if issuer.revision < invite.issuer.revision:
            raise binding_conflict()
        self.store.check_peer_slot(own, issuer)
        acceptance = Acceptance(
            invite_id=invite.invite_id,
            recipient=own,
            issuer_id=issuer.identity.instance_id,
        )
        receipt = self.https.post(
            issuer.domain, _ACCEPT, sign_payload(key, "accept", acceptance), PairReceipt
        )
        _verify_receipt(issuer.identity, "accept", acceptance, receipt)
        return self.store.save_peer(
            own,
            issuer,
            self.clock(),
            allow_new=True,
            acknowledged_revision=own.revision,
            generation=receipt.generation,
        )

    def receive_acceptance(self, signed):
        acceptance = signed.payload
        _, own = self._bound()
        recipient = acceptance.recipient
        if recipient.identity == own.identity:
            raise conflict("self_pairing", "不能与本实例配对")
        verify_signature(
            recipient.identity, "accept", acceptance.model_dump(), signed.signature
        )
        self.store.check_invitation(acceptance, self.clock())
        if (
            self.https.prove(recipient.domain, recipient.identity.instance_id)
            != recipient
        ):
            raise binding_conflict()
        key, generation = self.store.accept_invitation(acceptance, own, self.clock())
        return _receipt(key, "accept", acceptance, generation=generation)

    def _deactivate(self, instance_id, *, generation=None, notify=False):
        revoked, current = self.store.deactivate(
            instance_id, generation=generation, notify=notify
        )
        with connection(self.database, write=True) as db:
            db.execute(
                """UPDATE federation_outbox SET state='cancelled',draft=NULL,error_code='pairing_ended'
                   WHERE target_instance=? AND generation=? AND state IN ('pending','sending','uncertain')""",
                (instance_id, revoked),
            )
            db.execute(
                "DELETE FROM chat_app_uploads WHERE group_instance=? AND generation=?",
                (instance_id, revoked),
            )
            db.execute(
                "DELETE FROM chat_app_peer_uploads WHERE user_instance=? AND generation=? AND message_id IS NULL",
                (instance_id, revoked),
            )
            if current:
                db.execute(
                    """DELETE FROM federation_direct_messages WHERE confirmed=0 AND generation=? AND session_id IN (
                       SELECT id FROM federation_direct_sessions WHERE peer_instance=?)""",
                    (revoked, instance_id),
                )

    def unpair(self, target):
        self._deactivate(target.instance_id, notify=True)
        return target

    def receive_revocation(self, signed):
        notice = signed.payload
        key, own = self._bound()
        if notice.recipient != own.identity.instance_id:
            raise wrong_identity()
        peer = self.store.peer(notice.sender, include_inactive=True)
        verify_signature(peer.identity, "unpair", notice.model_dump(), signed.signature)
        self._deactivate(notice.sender, generation=notice.generation)
        return _receipt(key, "unpair", notice)

    def send_pending_revocation(self):
        claimed = self.store.next_revocation(self.clock())
        if claimed is None:
            return
        key, local, peer, generation = claimed
        try:
            self.prove_peer(peer)
            notice = PairRevocation(
                sender=local.instance_id,
                recipient=peer.identity.instance_id,
                generation=generation,
            )
            receipt = self.https.post(
                peer.domain, _UNPAIR, sign_payload(key, "unpair", notice), Receipt
            )
            _verify_receipt(peer.identity, "unpair", notice, receipt)
        except ContractError:
            return
        self.store.acknowledge_revocation(peer.identity.instance_id, generation)

    def queue_counts(self):
        peers = self.store.status().peers
        with connection(self.database) as db:
            counts = {
                (row["target_instance"], row["generation"]): row["queued_count"]
                for row in db.execute(
                    """SELECT target_instance,generation,count(*) AS queued_count FROM federation_outbox
                       WHERE state IN ('pending','sending','uncertain')
                       GROUP BY target_instance,generation"""
                )
            }
        items = []
        for peer in peers:
            instance_id = peer.identity.instance_id
            try:
                generation = self.store.generation(instance_id)
            except ContractError as error:
                if error.status != 403:
                    raise
                continue
            items.append(
                PeerQueueCount(
                    instance_id=instance_id,
                    queued_count=counts.get((instance_id, generation), 0),
                )
            )
        return PeerQueueCounts(peers=items)

    def refresh_peer(self, target):
        _, own = self._bound()
        peer = self.store.peer(target.instance_id)
        binding = self.prove_peer(peer, target.domain)
        return self.store.save_peer(own, binding, self.clock())

    def prove_peer(self, peer, domain=None):
        try:
            return self.https.prove(domain or peer.domain, peer.identity.instance_id)
        except VerifiedPeerConflict as error:
            self.store.record_conflict(peer, error.observed, self.clock())
            raise

    def receive_notice(self, signed):
        key, own = self._bound()
        notice = signed.payload
        binding = notice.binding
        if notice.recipient_id != own.identity.instance_id:
            raise wrong_identity()
        current = self.store.peer(binding.identity.instance_id)
        verify_signature(
            current.identity, "rebind", notice.model_dump(), signed.signature
        )
        if current.identity != binding.identity:
            raise wrong_identity()
        if binding.revision > current.revision:
            if self.prove_peer(current, binding.domain) != binding:
                raise binding_conflict()
            self.store.save_peer(own, binding, self.clock())
        elif binding.revision == current.revision and binding != current:
            raise binding_conflict()
        return _receipt(key, "rebind", notice)

    def send_pending_notice(self):
        claimed = self.store.claim_notice(self.clock())
        if claimed is None:
            return
        key, own, peer = claimed
        try:
            peer = self.prove_peer(peer)
            notice = BindingNotice(binding=own, recipient_id=peer.identity.instance_id)
            receipt = self.https.post(
                peer.domain, _REBIND, sign_payload(key, "rebind", notice), Receipt
            )
            _verify_receipt(peer.identity, "rebind", notice, receipt)
        except ContractError:
            # The claim leaves a durable retry time. A previous success with a
            # lost response is safe to replay and signs the same acknowledgement.
            return
        self.store.acknowledge_notice(peer.identity.instance_id, own.revision)


def register_federation_public(app, federation):
    @app.post(
        _PROOF,
        response_model=BindingProof,
        responses=_ERRORS,
        openapi_extra=_PUBLIC_AUTH,
    )
    def prove_federation_binding(body: BindingChallenge, response: Response):
        response.headers.update(_NO_STORE)
        return federation.binding_proof(body)

    @app.post(
        _ACCEPT,
        response_model=PairReceipt,
        responses=_ERRORS,
        openapi_extra=_PUBLIC_AUTH,
    )
    def accept_federation_pairing(body: Signed[Acceptance], response: Response):
        response.headers.update(_NO_STORE)
        return federation.receive_acceptance(body)

    @app.post(
        _REBIND, response_model=Receipt, responses=_ERRORS, openapi_extra=_PUBLIC_AUTH
    )
    def receive_federation_binding_notice(
        body: Signed[BindingNotice], response: Response
    ):
        response.headers.update(_NO_STORE)
        return federation.receive_notice(body)

    @app.post(
        _UNPAIR, response_model=Receipt, responses=_ERRORS, openapi_extra=_PUBLIC_AUTH
    )
    def receive_federation_revocation(body: Signed[PairRevocation], response: Response):
        response.headers.update(_NO_STORE)
        return federation.receive_revocation(body)


def register_federation_admin(app, federation, business_port, *, business_access=None):
    access = business_access or nullcontext

    def service():
        if federation is None:
            raise ContractError(503, "instance_unavailable", "请先启动业务服务")
        with access():
            yield federation

    instance = Depends(service)

    @app.get(ADMIN_PREFIX, response_model=FederationStatus)
    def federation_status(federation=instance):
        return federation.store.status()

    @app.get(
        ADMIN_PREFIX + "/events",
        response_model=FederationBindingEvents,
        responses=_ERRORS,
    )
    def federation_binding_events(
        after_sequence: int = Query(0, ge=0, le=9007199254740991),
        limit: int = Query(50, ge=1, le=100),
        federation=instance,
    ):
        return federation.store.binding_events(after_sequence, limit)

    @app.put(
        ADMIN_PREFIX + "/binding", response_model=InstanceBinding, responses=_ERRORS
    )
    def bind_federation_domain(body: BindDomain, federation=instance):
        return federation.bind(body, business_port)

    @app.post(
        ADMIN_PREFIX + "/invitations",
        response_model=Signed[Invitation],
        responses=_ERRORS,
    )
    def invite_federation_peer(body: PeerEndpoint, federation=instance):
        return federation.invite(body)

    @app.post(
        ADMIN_PREFIX + "/confirm", response_model=InstanceBinding, responses=_ERRORS
    )
    def confirm_federation_invitation(body: ConfirmInvitation, federation=instance):
        return federation.confirm(body)

    @app.post(
        ADMIN_PREFIX + "/peers/refresh",
        response_model=InstanceBinding,
        responses=_ERRORS,
    )
    def refresh_federation_peer(body: PeerEndpoint, federation=instance):
        return federation.refresh_peer(body)

    @app.post(
        ADMIN_PREFIX + "/peers/unpair", response_model=PeerSelector, responses=_ERRORS
    )
    def unpair_federation_peer(body: PeerSelector, federation=instance):
        return federation.unpair(body)

    @app.get(
        ADMIN_PREFIX + "/queue-counts",
        response_model=PeerQueueCounts,
        responses=_ERRORS,
    )
    def federation_queue_counts(federation=instance):
        return federation.queue_counts()
