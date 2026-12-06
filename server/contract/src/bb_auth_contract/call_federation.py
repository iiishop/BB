"""Direct-peer transport for Wave 3. These payloads never reach a client."""

from typing import Literal

from .call_ice import PeerIceServers, TurnCredential
from .calls import (
    CallCommand,
    CallId,
    CallInvite,
    CallLookup,
    CallOperation,
    CallOperationQuery,
    CallSignalPage,
    CallSignalQuery,
    CallState,
    CallStatus,
    Deadline,
    EndReason,
    Generation,
    Version,
)
from .federation import Hex32, PairGeneration
from .federation_chat import DirectMessage
from .federation_directory import LocalUserId, UserRef
from .wire import Wire


class CallActor(Wire):
    actor: UserRef
    session: Hex32


class PeerCallOperation(CallActor):
    request: CallInvite | CallCommand


class PeerCallStatus(CallActor):
    request: CallLookup


class PeerCallOperationQuery(CallActor):
    request: CallOperationQuery


class PeerCallSignals(CallActor):
    request: CallSignalQuery


class PeerCallReach(Wire):
    visitor: UserRef
    target: UserRef


class CallReachability(Wire):
    protocol: Literal["bb-audio-v1"] = "bb-audio-v1"
    online: bool
    allow_paired_relay: bool


class CallReplica(Wire):
    id: CallId
    pair_id: Hex32
    caller_instance: Hex32
    callee_instance: Hex32
    pair_generation: PairGeneration
    caller_id: LocalUserId
    callee_id: LocalUserId
    caller_session: Hex32
    callee_session: Hex32 | None
    caller_deadline: Deadline
    callee_deadline: Deadline | None
    state: CallState
    version: Version
    ice_generation: Generation
    offered: Literal[0, 1]
    answered: Literal[0, 1]
    caller_connected: Literal[0, 1]
    callee_connected: Literal[0, 1]
    connected_at: Deadline | None
    ended_at: Deadline | None
    end_reason: EndReason | None
    record_message: DirectMessage | None = None


class CallReplicaReceipt(Wire):
    id: CallId
    version: Version


class PeerIssueTurn(CallActor):
    call: CallReplica


class IssuedTurn(Wire):
    credential: TurnCredential | None


CLIENT_RESPONSE_LIMIT = 1024 * 1024
PEER_OPERATIONS = {
    "reach": (PeerCallReach, CallReachability),
    "operate": (PeerCallOperation, CallOperation),
    "read": (PeerCallStatus, CallStatus),
    "operation": (PeerCallOperationQuery, CallOperation),
    "signals": (PeerCallSignals, CallSignalPage),
    "push": (CallReplica, CallReplicaReceipt),
    "ice": (PeerCallStatus, PeerIceServers),
    "issue-turn": (PeerIssueTurn, IssuedTurn),
}
