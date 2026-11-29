"""Explicit listener: loopback only unless BB_ADMIN_LAN_HOSTS names private
addresses. Proxied requests and any unlisted Host stay rejected either way."""

import os
import time
from pathlib import Path

import uvicorn

from bb_server.admin import create_admin_app, is_lan_address, parse_lan_hosts
from bb_server.admin_profiles import AdminProfiles
from bb_server.federation_store import FederationStore
from bb_server.public_challenge import directory_for
from bb_server.public_runtime import PublicRuntime
from bb_server.update_runtime import UpdateRuntime


def is_elevated():
    if os.name == "nt":
        import ctypes

        return bool(ctypes.windll.shell32.IsUserAnAdmin())
    return os.geteuid() == 0


def main(*, federation_https=None):
    database = Path(os.environ["BB_ADMIN_DATABASE_PATH"]).resolve()
    business_database = Path(os.environ["BB_DATABASE_PATH"]).resolve()
    port = int(os.environ["BB_ADMIN_PORT"])
    lan_hosts = parse_lan_hosts(os.environ.get("BB_ADMIN_LAN_HOSTS"), port)
    bind = os.environ.get("BB_ADMIN_BIND") or ("0.0.0.0" if lan_hosts else "127.0.0.1")
    if bind != "0.0.0.0" and not is_lan_address(bind):
        raise ValueError("BB_ADMIN_BIND must be 0.0.0.0 or a private address")
    business_port = int(os.environ["BB_PORT"])
    for business_file in (business_database, FederationStore(business_database).path):
        if database == business_file or (
            database.exists()
            and business_file.exists()
            and database.samefile(business_file)
        ):
            raise ValueError("Management and business databases must be separate")
    if port == business_port:
        raise ValueError("Management and business ports must be separate")
    if is_elevated():
        raise RuntimeError("Run BB management as an unprivileged user")
    ui_directory = os.environ.get("BB_ADMIN_UI_DIRECTORY")
    if ui_directory and not Path(ui_directory).is_absolute():
        raise ValueError("BB_ADMIN_UI_DIRECTORY must be absolute")
    avatar_directory = os.environ.get("BB_AVATAR_DIRECTORY")
    profiles = (
        AdminProfiles(business_database, Path(avatar_directory).resolve(), time.time)
        if avatar_directory
        else None
    )
    runtime = PublicRuntime(
        database,
        business_port=business_port,
        challenge_directory=directory_for(business_database),
    )
    uvicorn.run(
        create_admin_app(
            database,
            port=port,
            public_runtime=runtime,
            ui_directory=ui_directory,
            business_database=business_database,
            business_port=business_port,
            federation_https=federation_https,
            update_runtime=UpdateRuntime.configured(database),
            business_profiles=profiles,
            lan_hosts=lan_hosts,
        ),
        host=bind,
        port=port,
        proxy_headers=False,
        access_log=False,
    )


if __name__ == "__main__":
    main()
