"""The management database owns the coturn secret and its configuration."""

import base64
import hmac
import os
import secrets
from dataclasses import dataclass, field
from pathlib import Path

from bb_auth_contract import ContractError
from bb_auth_contract.call_ice import (
    REFRESH_WINDOW,
    IceSettings,
    IceSettingsView,
    TurnCredential,
)

from .storage import connection


@dataclass(frozen=True)
class IceConfiguration:
    settings: IceSettings
    revision: int = 1
    secret: str | None = field(default=None, repr=False)

    def view(self):
        return IceSettingsView(
            **self.settings.model_dump(),
            revision=self.revision,
            has_secret=bool(self.secret),
        )

    def credential(self, now, *, identity=None):
        if not self.settings.turn_enabled or not self.secret:
            return None
        expiry = int(now) + self.settings.turn_ttl_seconds
        username = f"{expiry}:{identity or secrets.token_hex(16)}"
        password = base64.b64encode(
            hmac.digest(self.secret.encode(), username.encode(), "sha1")
        ).decode("ascii")
        return TurnCredential(
            urls=self.settings.turn_urls,
            username=username,
            credential=password,
            expires_at=expiry,
            refresh_at=expiry - REFRESH_WINDOW,
        )


def _configuration(row):
    return IceConfiguration(
        IceSettings.model_validate_json(row["settings"]),
        row["revision"],
        row["shared_secret"],
    )


def load(path: Path | None):
    if path is None or not path.is_file():
        return IceConfiguration(IceSettings())
    if os.name == "posix" and path.stat().st_mode & 0o077:
        raise RuntimeError("Management database must have mode 0600")
    with connection(path, existing=True) as db:
        if not db.execute(
            "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='call_ice_settings'"
        ).fetchone():
            return IceConfiguration(IceSettings())
        return _configuration(
            db.execute("SELECT * FROM call_ice_settings WHERE id=1").fetchone()
        )


def save(path, body, *, authorize):
    with connection(path, write=True, existing=True) as db:
        authorize(db)
        current = _configuration(
            db.execute("SELECT * FROM call_ice_settings WHERE id=1").fetchone()
        )
        if current.revision != body.expected_revision:
            raise ContractError(409, "stale_revision", "配置已更新，请重新读取后再保存")
        if body.clear_secret and body.shared_secret is not None:
            raise ContractError(
                422, "invalid_ice_settings", "请选择保留、替换或清除密钥"
            )
        secret = current.secret
        if body.clear_secret:
            secret = None
        elif body.shared_secret is not None:
            secret = body.shared_secret.get_secret_value()
        fields = body.model_dump(include=set(IceSettings.model_fields))
        settings = IceSettings.model_validate(fields)
        if settings.turn_enabled and (not settings.turn_urls or not secret):
            raise ContractError(
                422, "invalid_ice_settings", "启用 TURN 需要有效地址和共享密钥"
            )
        config = IceConfiguration(settings, current.revision + 1, secret)
        db.execute(
            "UPDATE call_ice_settings SET revision=?,settings=?,shared_secret=? WHERE id=1",
            (config.revision, settings.model_dump_json(), secret),
        )
    return config.view()
