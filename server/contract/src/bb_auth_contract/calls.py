"""Private one-to-one audio signaling shared by BB server and clients."""

from typing import Annotated, Literal

from pydantic import Field, model_validator

from .conversation import Account, LocalConversationRef
from .federation import Hex32, Origin, UserRef
from .wire import Wire

PREFIX = "/chat/app/calls"
PEER_PREFIX = "calls/"
PROTOCOL = "bb-audio-v1"
LEASE_SECONDS = 45
CallId = Annotated[str, Field(pattern=r"^[a-f0-9]{32}$")]
OperationId = Annotated[str, Field(pattern=r"^[A-Za-z0-9_-]{1,128}$")]
Version = Annotated[int, Field(ge=1, le=9007199254740991)]
Generation = Annotated[int, Field(ge=0, le=9007199254740991)]
Deadline = Annotated[float, Field(gt=0, allow_inf_nan=False)]
EndReason = Literal["completed", "missed", "rejected", "cancelled"]
CallState = Literal["ringing", "connecting", "active", "ended"]
BasicAction = Literal["accept", "reject", "busy", "cancel", "hangup"]
Action = Literal[
    "accept",
    "reject",
    "busy",
    "cancel",
    "offer",
    "answer",
    "candidate",
    "hangup",
    "ice_restart",
    "ice_restart_request",
    "renew",
]
SignalType = Literal["offer", "answer", "candidate", "ice_restart_request"]


class CallPeer(Wire):
    peer: UserRef


class CallInvite(CallPeer):
    protocol: Literal["bb-audio-v1"]
    operation_id: OperationId


class CallInviteByUser(Wire):
    user_id: Annotated[str, Field(pattern=r"^[a-f0-9]{64}$")]
    protocol: Literal["bb-audio-v1"]
    operation_id: OperationId


class CallLookup(CallPeer):
    call_id: CallId


class CallVersion(CallLookup):
    state_version: Version
    ice_generation: Generation
    expires_at: Deadline


class CallControl(CallVersion):
    operation_id: OperationId
    action: BasicAction


class CallCommand(CallVersion):
    operation_id: OperationId
    action: Action = Field(
        description=(
            "ice_restart_request lets the selected callee notify the selected caller once "
            "per ICE generation after acceptance. Only the caller's ice_restart advances it."
        ),
    )
    sdp: Annotated[str, Field(min_length=1, max_length=65536)] | None = Field(
        default=None, repr=False
    )
    candidate: Annotated[str, Field(min_length=1, max_length=4096)] | None = Field(
        default=None, repr=False
    )
    sdp_mid: Annotated[str, Field(max_length=128)] | None = None
    sdp_mline_index: Annotated[int, Field(ge=0, le=65535)] | None = None
    media_connected: Literal[True] | None = None

    @model_validator(mode="after")
    def check_signal(self):
        if (self.sdp is not None) != (self.action in ("offer", "answer")):
            raise ValueError("SDP is required only for an offer or answer")
        if (
            (self.candidate is not None) != (self.action == "candidate")
            or self.action != "candidate"
            and (self.sdp_mid is not None or self.sdp_mline_index is not None)
        ):
            raise ValueError("Candidate details are required only for a candidate")
        if self.media_connected and self.action != "renew":
            raise ValueError("Media confirmation is valid only when renewing the lease")
        if self.sdp is not None:
            lines = self.sdp.splitlines()
            media = [line.split() for line in lines if line.startswith("m=")]
            if (
                not media
                or any(
                    len(section) < 4
                    or section[0] != "m=audio"
                    or section[2] not in ("UDP/TLS/RTP/SAVPF", "TCP/TLS/RTP/SAVPF")
                    for section in media
                )
                or not any(line.startswith("a=fingerprint:") for line in lines)
            ):
                raise ValueError("SDP must negotiate DTLS-SRTP audio")
        return self


class CallOperationQuery(CallPeer):
    operation_id: OperationId


class CallStatus(Wire):
    call_id: CallId
    caller: UserRef
    callee: UserRef
    peer_user_id: Hex32
    peer_origin: Origin
    state: CallState
    state_version: Version
    ice_generation: Generation
    expires_at: Deadline
    accepted_here: bool
    selected: bool
    connected_at: Deadline | None = None
    ended_at: Deadline | None = None
    end_reason: EndReason | None = None


class CallOperation(Wire):
    operation_id: OperationId
    call: CallStatus
    collision: bool = False


class CallSignal(Wire):
    cursor: Version
    kind: SignalType
    ice_generation: Generation
    sdp: str | None = Field(default=None, repr=False)
    candidate: str | None = Field(default=None, repr=False)
    sdp_mid: str | None = None
    sdp_mline_index: int | None = None


class CallSignalQuery(CallVersion):
    after_cursor: Generation = Field(
        default=0,
        description="Last processed signal cursor. Reset to zero for each new ICE generation.",
    )
    include_ice_restart_requests: bool = Field(
        default=False,
        # Keep signed queries with the default value compatible with older peers.
        exclude_if=lambda value: not value,
        description=(
            "Opt in to receiving ice_restart_request signals on the selected caller device. "
            "These signals carry no SDP or candidate."
        ),
    )


class CallSignalPage(Wire):
    call: CallStatus
    items: list[CallSignal]
    next_cursor: Generation


class CallEventAddress(Wire):
    conversation: LocalConversationRef
    peer_account: Account | None = Field(
        default=None,
        description="Server-resolved local peer account. Null on cross-server calls.",
    )

    @model_validator(mode="after")
    def direct_address(self):
        if self.conversation.type != "direct":
            raise ValueError("voice events require a direct conversation")
        accounts = self.conversation.id.split(":")[1:]
        if len(accounts) == 1:
            if self.peer_account is not None:
                raise ValueError("cross-server voice events have no local peer account")
        elif self.peer_account not in accounts:
            raise ValueError(
                "local voice events require the peer account from the conversation"
            )
        return self


class CallEvent(CallEventAddress):
    version: Literal[1] = 1
    event_id: Version
    type: Literal["call.incoming", "call.changed"]
    occurred_at: str
    call: CallStatus


class CallRecord(Wire):
    call_id: CallId
    caller: UserRef
    callee: UserRef
    direction: Literal["outgoing", "incoming"]
    reason: EndReason
    duration_seconds: Generation | None = None
