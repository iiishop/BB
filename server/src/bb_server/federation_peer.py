"""Authenticated request/response exchange shared by direct-peer endpoints."""

from secrets import token_hex

from bb_auth_contract import ContractError
from bb_auth_contract.federation import PUBLIC_PREFIX, Signed
from bb_auth_contract.federation_directory import PeerCall, PeerResult

from .federation import payload_digest, sign_payload, verify_signature
from .federation_store import wrong_identity

_TTL = 60


class PeerExchange:
    def __init__(self, federation):
        self.federation = federation

    def call(
        self,
        peer,
        purpose,
        body,
        output_type,
        response_limit,
        *,
        generation=None,
        missing_code=None,
    ):
        key, local, _ = self.federation.store.local()
        identity = peer.identity
        actual = self.federation.store.generation(identity.instance_id)
        if generation is not None and actual != generation:
            raise ContractError(409, "pairing_changed", "互联已变更")
        self.federation.prove_peer(peer)
        if self.federation.store.generation(identity.instance_id) != actual:
            raise ContractError(409, "pairing_changed", "互联已变更")
        call = PeerCall[type(body)](
            sender=local.instance_id,
            recipient=identity.instance_id,
            nonce=token_hex(32),
            expires_at=int(self.federation.clock()) + _TTL,
            body=body,
            generation=actual,
        )
        signed = self.federation.https.post(
            peer.domain,
            PUBLIC_PREFIX + "/" + purpose,
            sign_payload(key, purpose, call),
            Signed[PeerResult[output_type]],
            response_limit=response_limit,
            **({"missing_code": missing_code} if missing_code else {}),
        )
        verify_signature(
            identity, purpose + "-reply", signed.payload.model_dump(), signed.signature
        )
        if signed.payload.request_digest != payload_digest(purpose, call):
            raise wrong_identity()
        if self.federation.store.generation(identity.instance_id) != actual:
            raise ContractError(409, "pairing_changed", "互联已变更")
        return signed.payload.body

    def authenticate(self, purpose, signed):
        key, local, binding = self.federation.store.local()
        call = signed.payload
        now = self.federation.clock()
        if (
            binding is None
            or call.recipient != local.instance_id
            or not now < call.expires_at <= now + _TTL * 2
        ):
            raise ContractError(
                403, "peer_call_rejected", "实例请求的接收方或有效期不符"
            )
        peer = self.federation.store.peer(call.sender)
        verify_signature(peer.identity, purpose, call.model_dump(), signed.signature)
        if self.federation.store.generation(call.sender) != call.generation:
            raise ContractError(403, "pairing_changed", "互联已变更")
        return key, local.instance_id

    @staticmethod
    def reply(key, purpose, call, body, output_type):
        result = PeerResult[output_type](
            request_digest=payload_digest(purpose, call), body=body
        )
        return sign_payload(key, purpose + "-reply", result)
