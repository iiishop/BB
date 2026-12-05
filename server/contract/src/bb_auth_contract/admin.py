"""Management wire types. No database, network or shell operations."""

from typing import Annotated, Literal
from uuid import UUID

from pydantic import (
    AwareDatetime,
    BaseModel,
    ConfigDict,
    Field,
    SecretStr,
    field_validator,
    model_validator,
)

from .chat import Account, OpaqueId, RecallInfo
from .conversation import GroupNumber
from .group import AvatarBytes, Name
from .profile import nickname

PREFIX = "/admin/api"
COOKIE = "bb_admin_session"
SESSION_SECONDS = 8 * 60 * 60


class AdminModel(BaseModel):
    model_config = ConfigDict(extra="forbid", hide_input_in_errors=True)


class AdminLogin(AdminModel):
    username: str = Field(strict=True, min_length=1, max_length=64)
    password: SecretStr = Field(min_length=1, max_length=1024)


class PasswordChange(AdminModel):
    old_password: SecretStr = Field(min_length=1, max_length=1024)
    new_password: SecretStr = Field(min_length=12, max_length=1024)


class AdminSession(AdminModel):
    username: Literal["admin"] = "admin"
    must_change_password: bool
    csrf_token: str = Field(repr=False)
    expires_at: float


class AdminChatRecallSummary(AdminModel):
    conversation_id: str
    message_id: OpaqueId
    position: int
    status: Literal["recalled"]
    recall: RecallInfo
    has_original: bool


class AdminChatRecall(AdminChatRecallSummary):
    original: dict | None


class AdminChatRecallPage(AdminModel):
    items: list[AdminChatRecallSummary]
    next_before: int | None


class AdminProfilePageQuery(AdminModel):
    after: Account | None = Field(
        default=None, description="Previous page's next_cursor."
    )
    limit: int = Field(default=50, ge=1, le=100)


class AdminProfileAvatar(AdminModel):
    avatar_url: str
    avatar_version: str


class AdminGroupCreator(AdminModel):
    account: Account
    username: str


class AdminUser(AdminGroupCreator, AdminProfileAvatar):
    registered_at: str | None = Field(
        description="UTC. Null for accounts predating registration timestamps."
    )
    last_spoke_at: str | None = Field(
        description="UTC. Null if no retained user-authored chat message exists."
    )


class AdminGroup(AdminProfileAvatar):
    group_number: GroupNumber
    name: Name
    creator: AdminGroupCreator
    created_at: str = Field(description="UTC creation time.")
    last_spoke_at: str | None = Field(
        description="UTC. Null if no retained user-authored group message exists."
    )
    status: Literal["active", "dissolved"]


class AdminGroupMember(AdminGroupCreator, AdminProfileAvatar):
    role: Literal["owner", "member"]


class AdminUserPage(AdminModel):
    items: list[AdminUser]
    next_cursor: Account | None


class AdminGroupPage(AdminModel):
    items: list[AdminGroup]
    next_cursor: GroupNumber | None


class AdminGroupMemberPage(AdminModel):
    items: list[AdminGroupMember]
    next_cursor: Account | None


class _AdminAvatarEdit(AdminModel):
    avatar: AvatarBytes | None = Field(
        default=None, description="PNG, JPEG or WebP, at most 5 MiB decoded."
    )
    reset_avatar: bool = Field(default=False, strict=True)

    @model_validator(mode="after")
    def validate_avatar_action(self):
        if self.avatar is not None and self.reset_avatar:
            raise ValueError("select one avatar action")
        return self


class AdminUserEdit(_AdminAvatarEdit):
    username: str | None = Field(
        default=None, description="Omit to preserve; trims to 3–24 characters."
    )

    @field_validator("username")
    @classmethod
    def normalize_username(cls, value):
        return nickname(value)

    @model_validator(mode="after")
    def require_change(self):
        if self.username is None and self.avatar is None and not self.reset_avatar:
            raise ValueError("select at least one profile field")
        return self


class AdminGroupEdit(_AdminAvatarEdit):
    name: Name | None = None

    @model_validator(mode="after")
    def require_change(self):
        if self.name is None and self.avatar is None and not self.reset_avatar:
            raise ValueError("select at least one profile field")
        return self


class NetworkSample(AdminModel):
    scope: Literal["host_network_interfaces"]
    status: Literal["warming_up", "available", "unavailable"]
    sampled_at: AwareDatetime = Field(
        description="UTC time of the latest sampling attempt"
    )
    window_seconds: float | None = Field(gt=0, allow_inf_nan=False)
    receive_bytes_per_second: float | None = Field(ge=0, allow_inf_nan=False)
    send_bytes_per_second: float | None = Field(ge=0, allow_inf_nan=False)


class StorageSample(AdminModel):
    scope: Literal["business_data_volume"]
    status: Literal["available", "unavailable"]
    sampled_at: AwareDatetime = Field(
        description="UTC time of the latest sampling attempt"
    )
    used_bytes: int | None = Field(ge=0)
    available_bytes: int | None = Field(ge=0)


class HomeMetrics(AdminModel):
    network: NetworkSample
    storage: StorageSample


class DraftSave(AdminModel):
    expected_version: int = Field(strict=True, ge=0)
    domain: str = Field(strict=True, max_length=253)

    @field_validator("domain")
    @classmethod
    def domain_name(cls, value):
        # Dedicated ASCII subdomain only; no URLs, IP literals, ports or wildcards.
        import re

        value = value.lower()
        labels = value.split(".")
        if (
            len(labels) < 3
            or not re.fullmatch(r"[a-z]{2,63}", labels[-1])
            or any(
                not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
                for label in labels
            )
        ):
            raise ValueError("A dedicated ASCII subdomain is required")
        return value


class ActiveConfig(AdminModel):
    domain: str
    verified_at: float
    instance_id: UUID
    tunnel_id: str


class PublicConfig(AdminModel):
    version: int = Field(ge=0)
    domain: str | None
    active: ActiveConfig | None


class ManualVerificationStart(AdminModel):
    expected_version: int = Field(strict=True, ge=0)


class ManualVerification(AdminModel):
    config_version: int = Field(ge=0)
    domain: str | None
    status: Literal["not_checked", "reachable", "target_mismatch", "failed"]
    checked_at: float | None = Field(description="Unix seconds at completion")


class ProbeStart(AdminModel):
    expected_version: int = Field(strict=True, ge=0)
    idempotency_key: UUID
    management_token: SecretStr | None = Field(default=None, max_length=4096)


Action = Literal[
    "install", "authorize", "create_and_connect", "verify", "reconcile", "local_admin"
]
Classification = Literal[
    "pending", "running", "passed", "failed", "unknown", "not_applicable"
]


class CheckResult(AdminModel):
    check: Literal[
        "installation", "service", "connection", "authorization", "route", "instance"
    ]
    classification: Classification
    issue_code: str | None
    message: str = Field(
        description="Allowlisted, sanitized user-facing detail; never raw subprocess/API output"
    )
    allowed_actions: list[Action]


class PlanCreate(AdminModel):
    expected_version: int = Field(strict=True, ge=0)
    probe_task_id: UUID
    action: Action


class ResourceIntent(AdminModel):
    kind: Literal["package", "service", "tunnel", "dns"]
    operation: Literal["create", "reuse"]
    name: str


class ActionPlan(AdminModel):
    plan_id: UUID
    config_version: int
    digest: str
    domain: str
    target_service: str = Field(
        description="Server-selected business listener only; never supplied by browser"
    )
    resources: list[ResourceIntent]
    public_scope: list[str]
    risks: list[str]
    requires_confirmation: Literal[True] = True
    expires_at: float


class PlanExecute(AdminModel):
    plan_id: UUID
    digest: str = Field(strict=True, min_length=64, max_length=64)
    expected_version: int = Field(strict=True, ge=0)
    idempotency_key: UUID
    confirmed: Literal[True]
    management_token: SecretStr | None = Field(default=None, max_length=4096)


class OwnedResource(AdminModel):
    kind: Literal["package", "service", "tunnel", "dns"]
    resource_id: str
    ownership: Literal["created_by_task", "reused", "unknown"]


class AdminTask(AdminModel):
    task_id: UUID
    seq: int = Field(ge=1)
    config_version: int
    kind: Literal["probe", "execute"]
    stage: Literal[
        "queued",
        "detecting",
        "awaiting_authorization",
        "awaiting_local_admin",
        "installing",
        "creating_tunnel",
        "creating_route",
        "connecting",
        "verifying",
        "reconciling",
        "finished",
    ]
    classification: Classification
    issue_code: str | None
    allowed_actions: list[Action]
    requires_confirmation: bool
    checks: list[CheckResult]
    resources: list[OwnedResource]
    message: str


class CurrentTask(AdminModel):
    task: AdminTask | None


class TaskAuthorization(AdminModel):
    management_token: SecretStr = Field(min_length=1, max_length=4096)


CommitSha = Annotated[str, Field(strict=True, pattern=r"^[0-9a-f]{40}$")]


class UpdateCheckRequest(AdminModel):
    pass


class UpdatePlan(AdminModel):
    plan_id: UUID
    running_sha: CommitSha
    target_sha: CommitSha
    expires_at: float


class UpdateCheck(AdminModel):
    state: Literal[
        "available",
        "up_to_date",
        "remote_unreachable",
        "version_unknown",
        "local_diverged",
        "local_modified",
        "unavailable",
        "update_in_progress",
    ]
    running_sha: CommitSha | None
    main_sha: CommitSha | None
    plan: UpdatePlan | None


class UpdateExecute(AdminModel):
    plan_id: UUID
    target_sha: CommitSha
    confirmed: Literal[True]

    @field_validator("confirmed", mode="before")
    @classmethod
    def exact_confirmation(cls, value):
        if value is not True:
            raise ValueError("Explicit confirmation is required")
        return value


class UpdateTask(AdminModel):
    plan_id: UUID
    from_sha: CommitSha
    target_sha: CommitSha
    state: Literal[
        "queued",
        "deploying",
        "succeeded",
        "failed",
        "rolled_back",
        "recovery_required",
    ]
    issue_code: (
        Literal[
            "interrupted",
            "target_changed",
            "source_unavailable",
            "preparation_failed",
            "backup_failed",
            "startup_failed",
            "recovery_failed",
        ]
        | None
    )


class CurrentUpdate(AdminModel):
    running_sha: CommitSha | None
    task: UpdateTask | None
