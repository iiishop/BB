"""Deployment settings the launcher remembers between runs."""

from __future__ import annotations

import json
import os
import sys
from dataclasses import asdict, dataclass
from pathlib import Path


def config_directory() -> Path:
    if sys.platform == "win32":
        base = os.environ.get("APPDATA") or (Path.home() / "AppData" / "Roaming")
        return Path(base) / "bb"
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "bb"
    return Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config") / "bb"


def config_path() -> Path:
    return config_directory() / "deploy.json"


def default_data_directory() -> Path:
    if sys.platform == "win32":
        base = os.environ.get("LOCALAPPDATA") or (Path.home() / "AppData" / "Local")
        return Path(base) / "bb"
    return Path.home() / ".local" / "share" / "bb"


@dataclass
class DeployConfig:
    data_directory: str = ""
    server_host: str = "127.0.0.1"
    server_port: int = 18980
    admin_enabled: bool = True
    admin_port: int = 9001
    admin_lan: bool = False
    lan_address: str = ""

    @classmethod
    def load(cls, path: Path | None = None) -> DeployConfig:
        config = cls(data_directory=str(default_data_directory()))
        try:
            raw = json.loads((path or config_path()).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return config
        if not isinstance(raw, dict):
            return config
        for name, default in (
            ("data_directory", config.data_directory),
            ("server_host", config.server_host),
            ("server_port", config.server_port),
            ("admin_enabled", config.admin_enabled),
            ("admin_port", config.admin_port),
            ("admin_lan", config.admin_lan),
            ("lan_address", config.lan_address),
        ):
            if name not in raw:
                continue
            value = raw[name]
            if isinstance(default, bool):
                setattr(config, name, bool(value))
            elif isinstance(default, int):
                try:
                    setattr(config, name, int(value))
                except (TypeError, ValueError):
                    continue
            elif isinstance(value, str):
                setattr(config, name, value)
        if not config.data_directory:
            config.data_directory = str(default_data_directory())
        return config

    def save(self, path: Path | None = None) -> Path:
        target = path or config_path()
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(
            json.dumps(asdict(self), ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        return target

    @property
    def root(self) -> Path:
        return Path(self.data_directory).expanduser()

    @property
    def database(self) -> Path:
        return self.root / "server" / "app.db"

    @property
    def avatars(self) -> Path:
        return self.root / "server" / "avatars"

    @property
    def media(self) -> Path:
        return self.root / "server" / "media"

    @property
    def admin_database(self) -> Path:
        return self.root / "admin" / "admin.db"

    def server_environment(self) -> dict[str, str]:
        return {
            "BB_DATABASE_PATH": str(self.database),
            "BB_AVATAR_DIRECTORY": str(self.avatars),
            "BB_MEDIA_DIRECTORY": str(self.media),
            "BB_HOST": self.server_host,
            "BB_PORT": str(self.server_port),
        }

    def admin_environment(self, ui_directory: Path) -> dict[str, str]:
        environment = {
            **self.server_environment(),
            "BB_ADMIN_DATABASE_PATH": str(self.admin_database),
            "BB_ADMIN_PORT": str(self.admin_port),
            "BB_ADMIN_UI_DIRECTORY": str(ui_directory),
        }
        if self.admin_lan and self.lan_address:
            environment["BB_ADMIN_LAN_HOSTS"] = f"{self.lan_address}:{self.admin_port}"
            environment["BB_ADMIN_BIND"] = "0.0.0.0"
        return environment

    def server_url(self) -> str:
        return f"http://{self.server_host}:{self.server_port}"

    def admin_url(self) -> str:
        host = self.lan_address if self.admin_lan and self.lan_address else "127.0.0.1"
        return f"http://{host}:{self.admin_port}/admin/"
