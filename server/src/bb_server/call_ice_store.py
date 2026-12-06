"""The management database owns managed coturn secrets."""

import base64
import hmac
import json
import os
import secrets
from dataclasses import dataclass, field
from pathlib import Path

from bb_auth_contract import ContractError
from bb_auth_contract.call_ice import (
    DEFAULT_TTL,
    REFRESH_WINDOW,
    CallIceServers,
    CallTurnServer,
    EffectiveTurnGroup,
    IceSettings,
    IceSettingsView,
    ManagedTurnGroup,
    TurnCredential,
    ice_endpoint,
)

from .storage import connection

PUBLIC_STUN_URLS = (
    "stun:stun.miwifi.com:3478",
    "stun:stun.hitv.com:3478",
    "stun:stun.chat.bilibili.com:3478",
    "stun:stun.qq.com:3478",
    "stun:stun.cloudflare.com:3478",
    "stun:global.stun.twilio.com:3478",
    "stun:stun.l.google.com:19302",
)
# Public test configuration documented by Metered Open Relay. Never persist
# these values in the administrator's managed TURN configuration.
PUBLIC_TURN_URLS = (
    "turn:staticauth.openrelay.metered.ca:80",
    "turn:staticauth.openrelay.metered.ca:80?transport=tcp",
    "turn:staticauth.openrelay.metered.ca:443",
    "turns:staticauth.openrelay.metered.ca:443?transport=tcp",
)
PUBLIC_TURN_AUTH = "openrelayprojectsecret"


@dataclass(frozen=True)
class TurnGroup:
    urls: tuple[str, ...]
    secret: str = field(repr=False)
    ttl: int
    source: str = "managed"

    def credential(self, now):
        expiry = int(now) + self.ttl
        username = f"{expiry}:{secrets.token_hex(16)}"
        password = base64.b64encode(
            hmac.digest(self.secret.encode(), username.encode(), "sha1")
        ).decode("ascii")
        return TurnCredential(
            urls=list(self.urls),
            username=username,
            credential=password,
            expires_at=expiry,
            refresh_at=expiry - REFRESH_WINDOW,
        )

    def effective(self):
        return EffectiveTurnGroup(urls=list(self.urls), source=self.source)


@dataclass(frozen=True)
class IceConfiguration:
    settings: IceSettings
    revision: int = 1
    secret: str | None = field(default=None, repr=False)
    additional: tuple[TurnGroup, ...] = ()

    @property
    def stun_urls(self):
        return self.settings.stun_urls or (
            list(PUBLIC_STUN_URLS) if self.settings.public_stun_enabled else []
        )

    def managed(self):
        primary = ()
        if self.settings.turn_enabled and self.secret:
            primary = (
                TurnGroup(
                    tuple(self.settings.turn_urls),
                    self.secret,
                    self.settings.turn_ttl_seconds,
                ),
            )
        return primary + self.additional

    def public(self):
        if self.settings.public_turn_enabled:
            return (
                TurnGroup(PUBLIC_TURN_URLS, PUBLIC_TURN_AUTH, DEFAULT_TTL, "public"),
            )
        return ()

    def view(self):
        return IceSettingsView(
            **self.settings.model_dump(),
            revision=self.revision,
            has_secret=bool(self.secret),
            managed_turn_groups=[
                ManagedTurnGroup(urls=list(group.urls)) for group in self.additional
            ],
            effective_stun_urls=self.stun_urls,
            effective_turn_groups=[
                group.effective() for group in self.managed() + self.public()
            ],
        )

    def client_servers(self, managed, borrowed, public):
        legacy = next(iter(managed), borrowed)
        # Paired relay is only requested when there is no managed local relay.
        ordered = [(credential, "managed") for credential in managed]
        if borrowed and not managed:
            ordered.append((borrowed, "paired"))
        ordered.extend((credential, "public") for credential in public)
        return CallIceServers(
            stun_urls=self.stun_urls,
            turn=legacy,
            public_stun_enabled=self.settings.public_stun_enabled,
            public_turn_enabled=self.settings.public_turn_enabled,
            turn_servers=[
                CallTurnServer(**credential.model_dump(), source=source)
                for credential, source in ordered
            ],
        )


def _configuration(row):
    settings = IceSettings.model_validate_json(row["settings"])
    # The business listener can read an admin_002 database before bb-admin
    # starts and upgrades it. It never mutates the management database.
    groups = json.loads(dict(row).get("managed_turn_groups", "[]"))
    return IceConfiguration(
        settings,
        row["revision"],
        row["shared_secret"],
        tuple(
            TurnGroup(tuple(group["urls"]), group["secret"], settings.turn_ttl_seconds)
            for group in groups
        ),
    )


def _require_private(path):
    if os.name == "posix" and path.stat().st_mode & 0o077:
        raise RuntimeError("Management database must have mode 0600")


def load(path: Path | None):
    if path is None or not path.is_file():
        return IceConfiguration(IceSettings())
    _require_private(path)
    with connection(path, existing=True) as db:
        if not db.execute(
            "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='call_ice_settings'"
        ).fetchone():
            return IceConfiguration(IceSettings())
        return _configuration(
            db.execute("SELECT * FROM call_ice_settings WHERE id=1").fetchone()
        )


def _invalid(message):
    raise ContractError(422, "invalid_ice_settings", message)


def _groups(current, body, ttl):
    if body.managed_turn_groups is None:
        return tuple(
            TurnGroup(group.urls, group.secret, ttl) for group in current.additional
        )
    groups = []
    used = set()
    for entry in body.managed_turn_groups:
        existing = entry.index
        if existing is not None and (
            existing in used or existing >= len(current.additional)
        ):
            _invalid("请重新载入后选择有效的 TURN 配置组")
        used.add(existing)
        secret = (
            entry.shared_secret.get_secret_value()
            if entry.shared_secret is not None
            else current.additional[existing].secret
            if existing is not None
            else None
        )
        if secret is None:
            _invalid("新增 TURN 配置组需要共享密钥")
        groups.append(TurnGroup(tuple(entry.urls), secret, ttl))
    return tuple(groups)


def save(path, body, *, authorize):
    _require_private(path)
    with connection(path, write=True, existing=True) as db:
        authorize(db)
        current = _configuration(
            db.execute("SELECT * FROM call_ice_settings WHERE id=1").fetchone()
        )
        if current.revision != body.expected_revision:
            raise ContractError(409, "stale_revision", "配置已更新，请重新读取后再保存")
        if body.clear_secret and body.shared_secret is not None:
            _invalid("请选择保留、替换或清除密钥")
        secret = current.secret
        if body.clear_secret:
            secret = None
        elif body.shared_secret is not None:
            secret = body.shared_secret.get_secret_value()
        fields = body.model_dump(include=set(IceSettings.model_fields))
        for flag in ("public_stun_enabled", "public_turn_enabled"):
            if flag not in body.model_fields_set:
                fields[flag] = getattr(current.settings, flag)
        settings = IceSettings.model_validate(fields)
        if settings.turn_enabled and (not settings.turn_urls or not secret):
            _invalid("启用 TURN 需要有效地址和共享密钥")
        groups = _groups(current, body, settings.turn_ttl_seconds)
        config = IceConfiguration(settings, current.revision + 1, secret, groups)
        managed = [
            ice_endpoint(url, ("turn", "turns"))
            for group in config.managed()
            for url in group.urls
        ]
        public = {ice_endpoint(url, ("turn", "turns")) for url in PUBLIC_TURN_URLS}
        if len(managed) != len(set(managed)) or public.intersection(managed):
            _invalid("每个 TURN 地址只能属于一个配置组，内置地址请使用公共中继开关")
        db.execute(
            """UPDATE call_ice_settings SET revision=?,settings=?,shared_secret=?,
               managed_turn_groups=? WHERE id=1""",
            (
                config.revision,
                settings.model_dump_json(),
                secret,
                json.dumps(
                    [{"urls": group.urls, "secret": group.secret} for group in groups]
                ),
            ),
        )
    return config.view()
